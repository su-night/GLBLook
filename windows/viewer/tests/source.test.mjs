import test from 'node:test';
import assert from 'node:assert/strict';
import { openGLB, MAX_BYTES, JSON_LIMIT, PreviewError } from '../source.js';
import { connect, CHUNK } from '../bridge.js';

function triangle(edit = () => {}) {
  const model = {
    asset: { version: '2.0' },
    buffers: [{ byteLength: 36 }],
    bufferViews: [{ buffer: 0, byteLength: 36 }],
    accessors: [{ bufferView: 0, count: 3, type: 'VEC3', componentType: 5126 }],
    scenes: [{ nodes: [0] }],
    nodes: [{ mesh: 0 }],
    meshes: [{ primitives: [{ attributes: { POSITION: 0 } }] }]
  };
  edit(model);
  const json = new TextEncoder().encode(JSON.stringify(model));
  const jsonLength = (json.length + 3) & ~3;
  const out = new ArrayBuffer(28 + jsonLength + 36);
  new Uint32Array(out, 0, 5).set([0x46546c67, 2, out.byteLength, jsonLength, 0x4e4f534a]);
  new Uint8Array(out, 20, jsonLength).fill(32).set(json);
  new Uint32Array(out, 20 + jsonLength, 2).set([36, 0x004e4942]);
  new Float32Array(out, 28 + jsonLength, 9).set([-1, -1, 0, 1, -1, 0, 0, 1, 0]);
  return out;
}

test('embedded GLB and exporter detection', async () => {
  const file = await openGLB(triangle());
  assert.equal(file.special, false);
  assert.equal(file.images, 0);
  const sample = triangle(m => { m.asset.generator = 'Snowbreak UE Viewer exports'; });
  assert.equal((await openGLB(sample)).special, true);
});

test('external buffers, images, and unsupported compressed assets are rejected', async () => {
  for (const uri of ['https://invalid.example/test.png', '../test.png', 'file:///C:/test.png', 'data:image/png;base64,AA==']) {
    await assert.rejects(openGLB(triangle(m => { m.buffers[0].uri = uri; })), PreviewError);
    await assert.rejects(openGLB(triangle(m => { m.images = [{ uri }]; })), PreviewError);
  }
  await assert.rejects(openGLB(triangle(m => { m.extensionsRequired = ['KHR_draco_mesh_compression']; })), PreviewError);
});

test('truncated chunks, cyclic nodes, oversized data, and invalid views are rejected', async () => {
  await assert.rejects(openGLB(triangle().slice(0, -1)), PreviewError);
  await assert.rejects(openGLB(triangle(m => { m.nodes[0].children = [0]; })), PreviewError);
  await assert.rejects(openGLB(triangle(m => { m.accessors[0].count = 8_000_000; })), PreviewError);
  await assert.rejects(openGLB(triangle(m => { m.bufferViews[0].byteOffset = 4; })), PreviewError);
  await assert.rejects(openGLB({size: MAX_BYTES+1}), PreviewError);
  const header = triangle().slice(0,20);
  const words = new Uint32Array(header);
  words[2] = JSON_LIMIT + 1024;
  words[3] = JSON_LIMIT + 4;
  await assert.rejects(openGLB({size: words[2], read: () => header}), /64 MiB/);
});

function webview(size, fetchRange) {
  const handlers = {};
  const stats = { requested: 0, released: 0, calls: 0 };
  let source, busy = false;
  const web = {
    addEventListener(type, fn) { handlers[type] = fn; },
    postMessage(text) {
      if (text === 'ready') return;
      assert.equal(busy, false);
      busy = true;
      const [, offset, count] = text.split(':').map(Number);
      assert.ok(count <= CHUNK && count > 0 && offset >= 0 && offset + count <= size);
      stats.requested += count;
      stats.calls++;
      queueMicrotask(() => handlers.sharedbufferreceived({getBuffer: () => fetchRange(offset, count)}));
    },
    releaseBuffer(buffer) {
      // Invalidate the host mapping immediately, as WebView2 does after release.
      structuredClone(buffer, {transfer: [buffer]});
      stats.released++;
      busy = false;
    }
  };
  connect(web, value => { source = value; }, error => { throw error; });
  handlers.message({data: { type: 'source', size }});
  return { source, stats };
}

test('9 MiB JSON and geometry above signed 32-bit offsets read without allocating the whole GLB', async () => {
  const gap = 2 ** 31;
  const small = triangle(m => {
    m.asset.extras = { text: 'x'.repeat(9 * 1024 * 1024) };
    m.accessors[0].byteOffset = gap;
    m.bufferViews[0].byteLength += gap;
    m.buffers[0].byteLength += gap;
  });
  const size = small.byteLength + gap;
  const view = new DataView(small);
  view.setUint32(8, size, true);
  view.setUint32(small.byteLength - 44, gap + 36, true);
  const { source, stats } = webview(size, (start,count) => {
    if (start >= size - 36) return small.slice(start - gap, start - gap + count);
    const bytes = new Uint8Array(count);
    const end = Math.min(start+count,small.byteLength-36);
    if (start < end) bytes.set(new Uint8Array(small, start, end-start));
    return bytes.buffer;
  });
  const file = await openGLB(source);
  const geometry = await file.loadBufferView(file.doc.accessors[0].bufferView);
  assert.deepEqual([...new Float32Array(geometry)], [-1,-1,0,1,-1,0,0,1,0]);
  assert.ok(stats.requested < 11 * 1024 * 1024);
  assert.equal(stats.released,stats.calls);
  assert.throws(() => file.loadBufferView(0), /384 MiB/);
});

test('range bridge serializes concurrent requests, releases buffers, rejects bad lengths', async () => {
  const {source,stats} = webview(CHUNK * 5, (start,count) => new Uint8Array(count).fill(start % 251).buffer);
  const [a,b] = await Promise.all([source.read(2, CHUNK+50), source.read(CHUNK*4,90)]);
  assert.equal(new Uint8Array(a)[CHUNK], (CHUNK+2)%251);
  assert.equal(new Uint8Array(b)[7], (CHUNK*4)%251);
  assert.equal(stats.calls,3);
  assert.equal(stats.released,3);
  await assert.rejects(source.read(-1,2),PreviewError);
  await assert.rejects(source.read(CHUNK*5,1),PreviewError);
  const broken = webview(CHUNK,(start,count) => new ArrayBuffer(count-1));
  await assert.rejects(broken.source.read(0,32),PreviewError);
  assert.equal(broken.stats.released,1);
});

test('image allocation adapts to multiple large maps; oversized images are skipped', async () => {
  const image = triangle(m => {
    m.images = Array.from({length: 12}, () => ({ bufferView: 0, mimeType: 'image/png' }));
  });
  const png = new DataView(image, image.byteLength-36);
  png.setUint32(0,0x89504e47);
  png.setUint32(16,4096);
  png.setUint32(20,4096);
  const model = await openGLB(image);
  const {options} = await model.loadImage(0);
  assert.equal(options.resizeWidth,undefined); // Unused images do not cost any budget.
  png.setUint32(16,8192);
  const scaled = await model.loadImage(1);
  assert.equal(scaled.options.resizeWidth,4096);
  assert.equal(scaled.options.resizeHeight,2048);
  png.setUint32(20,65535);
  assert.equal(await model.loadImage(2),null);
  assert.deepEqual(model.stats,{reduced:1, skipped:1});
});

test('JSON structural limits ignore delimiters and escaped quotes in strings', async () => {
  const largeName = triangle(m => { m.asset.extras = '["{'.repeat(101_000); });
  assert.equal((await openGLB(largeName)).images,0);
  const nested = triangle(m => { m.extras = Array.from({length: 100_001}, () => ({})); });
  await assert.rejects(openGLB(nested), /结构过于复杂/);
});

test('only the default scene and its referenced image headers are needed', async () => {
  const data = triangle(m => {
    m.scenes.push({nodes:[1]});
    m.nodes.push({mesh: 1});
    m.meshes.push({primitives:[{attributes:{POSITION:0},material:0}]});
    m.images = [{bufferView:0,mimeType:'image/png'}]; // Invalid but only in the other scene.
    m.textures = [{source:0}];
    m.materials = [{pbrMetallicRoughness:{baseColorTexture:{index:0}}}];
  });
  const result = await openGLB(data);
  assert.deepEqual(result.doc.scenes,[{nodes:[0]}]);
  assert.equal(result.stats.skipped,0);
});

test('animation-heavy tables are projected onto referenced static and per-clip records', async () => {
  const last = 100_100;
  const buffer = triangle(m => {
    const point = m.accessors[0], view = m.bufferViews[0];
    m.bufferViews = Array(last).fill({buffer:0,byteLength:12});
    m.bufferViews.push(view);
    m.accessors = Array(last).fill({bufferView:0,type:'VEC3',componentType:5126,count:1});
    m.accessors.push({...point,bufferView:last});
    m.accessors[1] = {bufferView:0,type:'SCALAR',componentType:5126,count:1};
    m.meshes[0].primitives[0].attributes.POSITION = last;
    m.animations = Array.from({length:128},(_,i) => ({
      name: 'clip "x" ' + i,
      samplers: [{input:1,output:i+2}],
      channels: [{sampler:0,target:{node:0,path:'translation'}}]
    }));
  });
  const file = await openGLB(buffer);
  assert.equal(file.doc.accessors.length,1);
  assert.equal(file.doc.bufferViews.length,1);
  assert.equal(file.doc.meshes[0].primitives[0].attributes.POSITION,0);
  assert.equal((await file.loadBufferView(0)).byteLength,36);
  assert.equal(file.animation.names[127],'clip "x" 127');
  const motion = await file.animation.loadAction(127);
  assert.deepEqual(motion.clip.samplers,[{input:0,output:1}]);
  assert.deepEqual([...motion.tracks[1]],[-1,-1,0]);
  await assert.rejects(file.animation.loadAction(128),PreviewError);
  await assert.rejects(file.animation.loadAction(0,AbortSignal.abort()), {name:'AbortError'});
});

test('bad optional actions leave the static mesh readable, bad mesh references fail', async () => {
  const file = await openGLB(triangle(m => {
    m.animations = [{channels:[],samplers:[{input:0,output:2147483647}]}];
  }));
  assert.equal(file.doc.accessors[0].count,3);
  await assert.rejects(file.animation.loadAction(0),PreviewError);
  await assert.rejects(openGLB(triangle(m => {m.meshes[0].primitives[0].attributes.POSITION=1;})), PreviewError);
  await assert.rejects(openGLB(triangle(m => {m.accessors[0].bufferView=Number.MAX_SAFE_INTEGER;})), PreviewError);
});

test('the scanner rejects broken syntax inside skipped arrays and duplicate escaped table keys',async () => {
  const original = triangle(m => { m.animations=[{name:'bad'}]; });
  const replace = (a,b) => {
    const copy = new Uint8Array(original.slice(0));
    const offset = new TextDecoder().decode(copy).indexOf(a);
    assert.ok(offset>=0);
    assert.equal(a.length,b.length);
    copy.set(new TextEncoder().encode(b), offset);
    return copy.buffer;
  };
  await assert.rejects(openGLB(replace('"bad"','[0,] ')), PreviewError);
  const buffer = replace('"animations"','"animatiOns"');
  assert.equal((await openGLB(buffer)).animation,null);
  const repeated = triangle(m => {m.extraTableHere = [];});
  const src = new Uint8Array(repeated);
  const key = new TextDecoder().decode(src).indexOf('"extraTableHere"');
  src.set(new TextEncoder().encode('"\\u0061ccessors"'),key);
  await assert.rejects(openGLB(repeated),PreviewError);
});
