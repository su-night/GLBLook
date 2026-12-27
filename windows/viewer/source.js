import { staticScene } from './static-scene.js';

// Bound allocations before the GLB reaches Three.js, and keep external resources
// out of the loader. The HTML policy and LoadingManager also reject network URLs.
const MiB = 1024 * 1024;
export const MAX_BYTES = 0xffffffff; // GLB v2 uses an unsigned 32-bit length.
export const JSON_LIMIT = 64 * MiB;
const GEOMETRY_LIMIT = 384 * MiB;
const COMPRESSED_IMAGE_LIMIT = 256 * MiB;
export class PreviewError extends Error {}

function requireValid(condition, text = '模型结构无效或文件尚未下载完整。') {
  if (!condition) throw new PreviewError(text);
}

// Check dimensions before ImageBitmap allocates the decoded image. Only raster
// formats with in-buffer data are accepted, including for files with bad MIME tags.
function imageDimensions(bytes, mimeType) {
  if (mimeType === 'image/png' && bytes.byteLength >= 24 && bytes.getUint32(0) === 0x89504e47) {
    return [bytes.getUint32(16), bytes.getUint32(20)];
  }
  if (mimeType === 'image/webp' && bytes.byteLength >= 30 && bytes.getUint32(8) === 0x57454250) {
    switch (bytes.getUint32(12)) {
      case 0x56503820: // VP8
        return [bytes.getUint16(26,true) & 16383, bytes.getUint16(28,true) & 16383];
      case 0x5650384c: { // VP8L
        const bits = bytes.getUint32(21,true);
        return [(bits & 16383)+1, ((bits >>> 14) & 16383)+1];
      }
      case 0x56503858: { // VP8X
        const dim = i => bytes.getUint16(i,true) + bytes.getUint8(i+2)*65536 + 1;
        return [dim(24),dim(27)];
      }
    }
  }
  if (mimeType === 'image/jpeg' && bytes.byteLength >= 4 && bytes.getUint16(0) === 0xffd8) {
    let offset = 2;
    while (offset+9 <= bytes.byteLength && bytes.getUint8(offset) === 0xff) {
      const code = bytes.getUint8(++offset);
      if (code === 0xff) continue;
      ++offset;
      if (code >= 0xc0 && code <= 0xcf && ![0xc4,0xc8,0xcc].includes(code)) {
        return [bytes.getUint16(offset+5),bytes.getUint16(offset+3)];
      }
      const size = bytes.getUint16(offset);
      if (size < 2 || code === 0xda || code === 0xd9) break;
      offset += size;
    }
  }
  throw new PreviewError('贴图损坏或格式不匹配，请使用内嵌 PNG、JPEG 或 WebP。');
}

function parseScene(data) {
  try {
    return staticScene(data, message => { throw new PreviewError(message); });
  } catch (error) {
    if (error instanceof PreviewError) throw error;
    throw new PreviewError('GLB 场景描述无效。');
  }
}

// ArrayBuffer is convenient for local tests. The Windows host instead exposes
// {size, read(offset, length)}. In neither case is the entire BIN chunk copied.
export async function openGLB(input) {
  const source = input instanceof ArrayBuffer
    ? { size: input.byteLength, read: (start, count) => input.slice(start, start + count) }
    : input;
  requireValid(Number.isSafeInteger(source?.size) && source.size >= 28 && source.size <= MAX_BYTES,
    '文件大小与 GLB 2.0 格式不符。');
  async function read(start, count) {
    requireValid(Number.isSafeInteger(start) && Number.isSafeInteger(count) &&
      start >= 0 && count > 0 && count <= source.size - start);
    const data = await source.read(start, count);
    requireValid(data instanceof ArrayBuffer && data.byteLength === count, '模型读取不完整。');
    return data;
  }
  const header = new DataView(await read(0, 20));
  const word = offset => header.getUint32(offset, true);
  requireValid(word(0) === 0x46546c67 && word(4) === 2 && word(16) === 0x4e4f534a, '仅支持 GLB 2.0 模型。');
  const jsonLength = word(12);
  const binStart = 28 + jsonLength;
  requireValid(word(8) === source.size && jsonLength % 4 === 0 && binStart <= source.size);
  requireValid(jsonLength <= JSON_LIMIT, '场景描述 JSON 超过 64 MiB，请精简元数据或动画后重试。');
  const bin = new DataView(await read(binStart - 8, 8));
  const binLength = bin.getUint32(0, true);
  requireValid(bin.getUint32(4, true) === 0x004e4942 && binLength % 4 === 0 && binStart + binLength === source.size,
    '请使用带有内嵌二进制数据的 GLB 模型。');
  // Feed the validated object directly to GLTFLoader instead of parsing it twice.
  const { doc, names, action } = parseScene(await read(20, jsonLength));
  delete doc.extras;
  if (doc.asset) delete doc.asset.extras;
  doc.animations = [];
  const internalOnly = '只允许模型内嵌资源，请移除外部引用后重新导出。';
  requireValid(doc.asset?.version === '2.0' && doc.buffers?.length === 1 && doc.buffers[0].uri === undefined, internalOnly);
  const bytes = doc.buffers[0].byteLength;
  requireValid(Number.isInteger(bytes) && bytes > 0 && bytes <= binLength && binLength - bytes < 4);
  for (const ext of doc.extensionsRequired ?? []) {
    requireValid(['KHR_materials_unlit', 'KHR_materials_emissive_strength', 'KHR_texture_transform',
      'KHR_mesh_quantization', 'EXT_texture_webp'].includes(ext),
      '此模型依赖尚未支持的 GLB 扩展，请导出未压缩的标准 GLB。');
  }
  const views = doc.bufferViews ?? [];
  const images = doc.images ?? [];
  requireValid(images.length <= 256 && views.length <= 50_000, '模型的内嵌资源过多。');
  for (const view of views) {
    const offset = view.byteOffset ?? 0;
    requireValid(view.buffer === 0 && Number.isInteger(offset) && offset >= 0 &&
      Number.isInteger(view.byteLength) && view.byteLength > 0 && offset + view.byteLength <= bytes);
    requireValid(!view.extensions?.EXT_meshopt_compression, '暂不支持 meshopt 压缩。');
  }
  for (const image of images) {
    requireValid(image.uri === undefined && Number.isInteger(image.bufferView) && views[image.bufferView], internalOnly);
    requireValid(['image/png', 'image/jpeg', 'image/webp'].includes(image.mimeType), '只支持 PNG、JPEG 和 WebP 内嵌贴图。');
  }
  // A single glTF bufferView may encompass most of a multi-gigabyte file.
  // Rebase distant accessors onto small virtual views. Interleaved attributes
  // sharing one span keep the same view, so the loader only requests it once.
  const originalViewCount = views.length;
  const slices = new Map();
  let elements = 0;
  for (const accessor of doc.accessors ?? []) {
    requireValid(!accessor.sparse && Number.isInteger(accessor.bufferView) && accessor.bufferView < originalViewCount && views[accessor.bufferView],
      '暂不支持稀疏或缺失缓冲区的网格数据。');
    requireValid(Number.isInteger(accessor.count) && accessor.count > 0 && accessor.count <= 6_000_000);
    const view = views[accessor.bufferView];
    if (view.byteLength > 4 * MiB) {
      const width = {5120:1,5121:1,5122:2,5123:2,5125:4,5126:4}[accessor.componentType];
      const lanes = {SCALAR:1,VEC2:2,VEC3:3,VEC4:4,MAT2:4,MAT3:9,MAT4:16}[accessor.type];
      const element = width * lanes, step = view.byteStride ?? element;
      const offset = accessor.byteOffset ?? 0;
      requireValid(Number.isInteger(step) && step >= element && step <= 252 &&
        Number.isInteger(offset) && offset >= 0 && offset + (accessor.count-1)*step + element <= view.byteLength);
      const start = step === element ? offset : Math.floor(offset / step) * step;
      const span = Math.min(view.byteLength - start, accessor.count * step);
      const key = [accessor.bufferView,start,span].join('/');
      if (!slices.has(key)) {
        requireValid(slices.size < 50_000, '几何数据区间过多。');
        slices.set(key, views.length);
        views.push({ ...view, byteOffset: (view.byteOffset ?? 0)+start, byteLength: span });
      }
      accessor.bufferView = slices.get(key);
      accessor.byteOffset = offset - start;
    }
    elements += accessor.count;
    requireValid(elements <= 32_000_000, '网格数据超过预览上限。');
  }
  // A cyclic hierarchy can leave the loader waiting for its own dependencies.
  const nodes = doc.nodes ?? [];
  requireValid(nodes.length <= 50_000 && doc.scenes?.length > 0);
  // GLTFLoader normally resolves every scene, even those never displayed.
  const active = doc.scene ?? 0;
  requireValid(Number.isInteger(active) && doc.scenes[active]);
  doc.scenes = [doc.scenes[active]];
  doc.scene = 0;
  const visited = new Set();
  const materials = new Set();
  let triangles = 0, vertices = 0, parts = 0;
  for (const scene of doc.scenes) {
    visited.clear();
    const stack = (scene.nodes ?? []).map(id => ({ id, depth: 0 }));
    while (stack.length) {
      const { id, depth } = stack.pop();
      requireValid(Number.isInteger(id) && nodes[id] && !visited.has(id) && depth < 256, '模型节点层级无效。');
      visited.add(id);
      const node = nodes[id];
      requireValid(!node.extensions?.EXT_mesh_gpu_instancing, '暂不支持 GPU 实例化网格。');
      for (const child of node.children ?? []) stack.push({ id: child, depth: depth + 1 });
      if (node.mesh === undefined) continue;
      for (const part of doc.meshes[node.mesh].primitives) {
        if (part.material !== undefined) materials.add(part.material);
        const count = doc.accessors[part.attributes.POSITION].count;
        vertices += count;
        const indices = part.indices === undefined ? count : doc.accessors[part.indices].count;
        triangles += part.mode === 5 || part.mode === 6 ? indices - 2 : indices / 3;
        requireValid(++parts <= 4096 && vertices <= 1_500_000 && triangles <= 2_000_000,
          '模型过于复杂，超过快速预览上限。');
      }
    }
  }
  // The loader caches geometry views. Only count views it actually asks for.
  let geometry = 0;
  function loadBufferView(index) {
    const view = views[index];
    requireValid(Number.isInteger(index) && view);
    geometry += view.byteLength;
    requireValid(geometry <= GEOMETRY_LIMIT, '当前场景的网格和骨骼缓冲区超过 384 MiB。');
    return read(binStart + (view.byteOffset ?? 0), view.byteLength);
  }

  // Inspect headers for materials in the active scene. Small images keep their
  // resolution even when another texture must be reduced to stay in budget.
  const stats = { reduced: 0, skipped: 0 };
  const referenced = new Set();
  for (const id of materials) {
    const mat = doc.materials[id];
    for (const group of [mat, mat.pbrMetallicRoughness, ...Object.values(mat.extensions ?? {})]) {
      for (const [name, ref] of Object.entries(group ?? {})) {
        if (!name.endsWith('Texture') || !Number.isInteger(ref?.index)) continue;
        const texture = doc.textures[ref.index];
        const image = texture.extensions?.EXT_texture_webp?.source ?? texture.source;
        requireValid(Number.isInteger(image) && images[image]);
        referenced.add(image);
      }
    }
  }
  async function dimensions(index) {
    const image = images[index];
    requireValid(Number.isInteger(index) && image);
    const view = views[image.bufferView];
    if (view.byteLength > COMPRESSED_IMAGE_LIMIT) return null;
    const offset = binStart + (view.byteOffset ?? 0);
    const prefix = await read(offset, Math.min(view.byteLength, image.mimeType === 'image/jpeg' ? MiB : 32));
    const [width, height] = imageDimensions(new DataView(prefix), image.mimeType);
    requireValid(width > 0 && height > 0, '贴图尺寸无效。');
    if (width > 16384 || height > 16384 || width * height > 64 * MiB) return null;
    return {width, height};
  }
  const plan = new Map();
  for (const index of referenced) plan.set(index, await dimensions(index));
  let remaining = 48 * MiB;
  const pixels = (w,h,side) => {
    const scale = Math.min(1, side / Math.max(w,h));
    return Math.max(1,Math.floor(w * scale)) * Math.max(1,Math.floor(h * scale));
  };
  let side = 4096;
  while (side > 1) {
    let total = 0;
    for (const shape of plan.values()) if (shape) total += pixels(shape.width,shape.height,side);
    if (total <= remaining) break;
    side = Math.floor(side * 0.9);
  }
  async function loadImage(index) {
    const shape = plan.has(index) ? plan.get(index) : await dimensions(index);
    if (!shape) { stats.skipped++; return null; }
    const {width,height} = shape;
    const count = pixels(width,height,side);
    if (count > remaining) { stats.skipped++; return null; }
    remaining -= count;
    const image = images[index];
    const view = views[image.bufferView];
    const scale = Math.min(1, side / Math.max(width,height));
    const options = { colorSpaceConversion: 'none', premultiplyAlpha: 'none' };
    if (scale < 1) {
      stats.reduced++;
      options.resizeWidth = Math.max(1, Math.floor(width * scale));
      options.resizeHeight = Math.max(1, Math.floor(height * scale));
      options.resizeQuality = 'medium';
    }
    const data = await read(binStart + (view.byteOffset ?? 0), view.byteLength);
    return { data, mime: image.mimeType, options };
  }
  const special = doc.asset.generator?.includes('Snowbreak UE Viewer') ?? false;
  async function loadAction(index, signal) {
    signal?.throwIfAborted();
    const { clip, accessors, bufferViews } = action(index);
    const ranges = [];
    let total = 0;
    for (const [i, a] of accessors.entries()) {
      const v = bufferViews[a.bufferView];
      const width = {SCALAR:1, VEC3:3, VEC4:4}[a.type] * 4;
      const offset = v.byteOffset ?? 0, start = a.byteOffset ?? 0, length = a.count * width;
      requireValid(v.buffer === 0 && !v.extensions?.EXT_meshopt_compression &&
        Number.isInteger(offset) && offset >= 0 && Number.isInteger(v.byteLength) &&
        v.byteLength > 0 && v.byteLength <= bytes-offset &&
        !a.sparse && a.componentType === 5126 && !a.normalized && !v.byteStride &&
        Number.isInteger(start) && start >= 0 && (offset + start) % 4 === 0 &&
        Number.isInteger(a.count) && a.count > 0 && length <= v.byteLength-start,
        '此动作使用了无效或不支持的关键帧格式。');
      total += length;
      requireValid(total <= 96 * MiB, '单个动作的关键帧超过预览预算。');
      ranges.push({ offset: offset + start, length, i });
    }
    // Merge adjacent time/value streams to avoid one native message per bone.
    ranges.sort((a,b) => a.offset - b.offset);
    const tracks = [];
    for (let i = 0; i < ranges.length;) {
      signal?.throwIfAborted();
      const start = ranges[i].offset;
      let end = start + ranges[i].length, j = i + 1;
      while (j < ranges.length && ranges[j].offset <= end &&
             ranges[j].offset + ranges[j].length - start <= 4 * MiB) {
        end = Math.max(end, ranges[j].offset + ranges[j].length);
        j++;
      }
      const chunk = await read(binStart + start, end - start);
      for (; i < j; i++) {
        const r = ranges[i];
        tracks[r.i] = new Float32Array(chunk, r.offset-start, r.length / 4);
      }
    }
    signal?.throwIfAborted();
    return {clip, tracks, accessors};
  }

  return { doc, special, images: images.length, stats, loadBufferView, loadImage,
    animation: action ? { names, loadAction } : null };
}
