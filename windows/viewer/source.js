// Bound allocations before the GLB reaches Three.js, and keep external resources
// out of the loader. The HTML policy and LoadingManager also reject network URLs.
const MiB = 1024 * 1024;
export const MAX_BYTES = 256 * MiB;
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

export function readHeader(buffer) {
  requireValid(buffer instanceof ArrayBuffer && buffer.byteLength >= 28 && buffer.byteLength <= MAX_BYTES,
    '请选择不超过 256 MiB 的 GLB 文件。');
  const header = new DataView(buffer);
  const word = offset => header.getUint32(offset, true);
  requireValid(word(0) === 0x46546c67 && word(4) === 2 && word(16) === 0x4e4f534a, '仅支持 GLB 2.0 模型。');
  const jsonLength = word(12);
  const binStart = 28 + jsonLength;
  requireValid(word(8) === buffer.byteLength && jsonLength % 4 === 0 && binStart <= word(8));
  requireValid(jsonLength <= 8 * MiB, '场景描述超过 8 MiB。');
  const binLength = word(binStart - 8);
  requireValid(word(binStart - 4) === 0x004e4942 && binStart + binLength === word(8),
    '请使用带有内嵌二进制数据的 GLB 模型。');
  const json = new TextDecoder().decode(new Uint8Array(buffer, 20, jsonLength));
  const doc = JSON.parse(json);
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
  let aggregate = 0;
  for (const view of views) {
    const offset = view.byteOffset ?? 0;
    requireValid(view.buffer === 0 && Number.isInteger(offset) && offset >= 0 &&
      Number.isInteger(view.byteLength) && view.byteLength > 0 && offset + view.byteLength <= bytes);
    requireValid(!view.extensions?.EXT_meshopt_compression, '暂不支持 meshopt 压缩。');
    aggregate += view.byteLength;
    requireValid(aggregate <= MAX_BYTES, '缓冲区数据超过预览上限。');
  }
  let pixels = 0;
  for (const image of images) {
    requireValid(image.uri === undefined && Number.isInteger(image.bufferView) && views[image.bufferView], internalOnly);
    const view = views[image.bufferView];
    const imageBytes = new DataView(buffer, binStart + (view.byteOffset ?? 0), view.byteLength);
    const [width, height] = imageDimensions(imageBytes, image.mimeType);
    pixels += width * height;
    requireValid(width > 0 && height > 0 && width <= 8192 && height <= 8192 && pixels <= 64*MiB,
      '贴图尺寸或总像素数超过快速预览上限。');
  }
  let elements = 0;
  for (const accessor of doc.accessors ?? []) {
    requireValid(!accessor.sparse && Number.isInteger(accessor.bufferView) && views[accessor.bufferView],
      '暂不支持稀疏或缺失缓冲区的网格数据。');
    requireValid(Number.isInteger(accessor.count) && accessor.count > 0 && accessor.count <= 6_000_000);
    elements += accessor.count;
    requireValid(elements <= 32_000_000, '网格数据超过预览上限。');
  }
  // A cyclic hierarchy can leave the loader waiting for its own dependencies.
  const nodes = doc.nodes ?? [];
  requireValid(nodes.length <= 50_000 && doc.scenes?.length > 0);
  const visited = new Set();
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
        const count = doc.accessors[part.attributes.POSITION].count;
        vertices += count;
        const indices = part.indices === undefined ? count : doc.accessors[part.indices].count;
        triangles += part.mode === 5 || part.mode === 6 ? indices - 2 : indices / 3;
        requireValid(++parts <= 4096 && vertices <= 1_500_000 && triangles <= 2_000_000,
          '模型过于复杂，超过快速预览上限。');
      }
    }
  }
  return { special: doc.asset.generator?.includes('Snowbreak UE Viewer') ?? false, images: images.length };
}

// Decode each message separately. Padding is allowed at every chunk boundary.
export function receiver(complete, fail) {
  let bytes, offset;
  return message => {
    try {
      if (message.type === 'begin') {
        requireValid(Number.isInteger(message.size) && message.size > 0 && message.size <= MAX_BYTES,
          '请选择不超过 256 MiB 的 GLB 文件。');
        bytes = new Uint8Array(message.size);
        offset = 0;
      } else if (message.type === 'chunk' && bytes) {
        const chunk = atob(message.data);
        requireValid(offset + chunk.length <= bytes.length);
        for (let i = 0; i < chunk.length; i++) bytes[offset++] = chunk.charCodeAt(i);
      } else if (message.type === 'end' && bytes) {
        requireValid(offset === bytes.length);
        const buffer = bytes.buffer;
        bytes = undefined;
        complete(buffer);
      }
    } catch (error) {
      bytes = undefined;
      fail(error);
    }
  };
}
