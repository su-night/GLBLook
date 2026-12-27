import test from 'node:test';
import assert from 'node:assert/strict';
import { readHeader, receiver, MAX_BYTES, PreviewError } from '../source.js';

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

test('embedded GLB and exporter detection', () => {
  assert.deepEqual(readHeader(triangle()), { special: false, images: 0 });
  const sample = triangle(m => { m.asset.generator = 'Snowbreak UE Viewer exports'; });
  assert.equal(readHeader(sample).special, true);
});

test('external buffers, images, and unsupported compressed assets are rejected', () => {
  for (const uri of ['https://invalid.example/test.png', '../test.png', 'file:///C:/test.png', 'data:image/png;base64,AA==']) {
    assert.throws(() => readHeader(triangle(m => { m.buffers[0].uri = uri; })), PreviewError);
    assert.throws(() => readHeader(triangle(m => { m.images = [{ uri }]; })), PreviewError);
  }
  assert.throws(() => readHeader(triangle(m => { m.extensionsRequired = ['KHR_draco_mesh_compression']; })), PreviewError);
});

test('truncated chunks, cyclic nodes, oversized data, and invalid views are rejected', () => {
  assert.throws(() => readHeader(triangle().slice(0, -1)), PreviewError);
  assert.throws(() => readHeader(triangle(m => { m.nodes[0].children = [0]; })), PreviewError);
  assert.throws(() => readHeader(triangle(m => { m.accessors[0].count = 8_000_000; })), PreviewError);
  assert.throws(() => readHeader(triangle(m => { m.bufferViews[0].byteOffset = 4; })), PreviewError);
});

test('bridge decodes independently padded chunks and checks their combined length', () => {
  const output = [], errors = [];
  const receive = receiver(buffer => output.push(new Uint8Array(buffer)), error => errors.push(error));
  receive({ type: 'begin', size: MAX_BYTES+1 });
  receive({ type: 'begin', size: 8 });
  receive({ type: 'chunk', data: 'AQI=' });
  receive({ type: 'end' });
  receive({ type: 'begin', size: 1 });
  receive({ type: 'chunk', data: 'AQI=' });
  receive({ type: 'end' });
  assert.equal(errors.length, 3);
  assert.equal(output.length, 0);
  receive({ type: 'begin', size: 3 });
  receive({ type: 'chunk', data: 'AQI=' });
  receive({ type: 'chunk', data: 'Aw==' });
  receive({ type: 'end' });
  assert.deepEqual(output, [Uint8Array.of(1,2,3)]);
});

test('declared texture dimensions must fit the decoded pixel budget', () => {
  const image = triangle(m => { m.images = [{ bufferView: 0, mimeType: 'image/png' }]; });
  const png = new DataView(image, image.byteLength - 36);
  png.setUint32(0,0x89504e47);
  png.setUint32(16,32);
  png.setUint32(20,48);
  assert.equal(readHeader(image).images, 1);
  png.setUint32(20,65535);
  assert.throws(() => readHeader(image), PreviewError);
});
