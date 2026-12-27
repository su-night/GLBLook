import * as THREE from 'three';
import { GLTFLoader } from 'three/addons/loaders/GLTFLoader.js';
import { PreviewError } from './source.js';

// Bind a small, independent clip document to the live rig. Discarding its
// loader releases its accessor cache when switching, without reloading the mesh.
async function decodeClip(animation, index, nodes, signal) {
  const {clip, tracks, accessors} = await animation.loadAction(index, signal);
  const check = ok => { if (!ok) throw new PreviewError('动画关键帧无效。'); };
  const tested = new Set();
  for (const track of tracks) check(track.every(Number.isFinite));
  clip.channels = clip.channels.filter(channel => nodes.has(channel.target?.node));
  check(clip.channels.length > 0);
  for (const { sampler, target } of clip.channels) {
    const s = clip.samplers[sampler];
    check(s && ['STEP','LINEAR','CUBICSPLINE'].includes(s.interpolation ?? 'LINEAR'));
    const times = tracks[s.input];
    check(accessors[s.input].type === 'SCALAR' && times[0] >= 0);
    if (!tested.has(times)) {
      for (let i = 1; i < times.length; i++) check(times[i] > times[i-1]);
      tested.add(times);
    }
    const path = target.path;
    const type = {rotation:'VEC4',translation:'VEC3',scale:'VEC3',weights:'SCALAR'}[path];
    check(type && accessors[s.output].type === type);
    let width = 1;
    if (path === 'weights') {
      const node = nodes.get(target.node);
      const mesh = node.morphTargetInfluences ? node : node.children.find(c => c.morphTargetInfluences);
      width = mesh?.morphTargetInfluences?.length;
      check(width > 0);
    }
    check(accessors[s.output].count === width * times.length * (s.interpolation === 'CUBICSPLINE' ? 3 : 1));
  }
  // Use the same glTF interpolants as Three.js, including quaternion and cubic splines.
  const loader = new GLTFLoader();
  loader.register(() => ({
    name: 'GLBLookTracks',
    loadNode: key => Promise.resolve(nodes.get(key)),
    loadBufferView: key => Promise.resolve(tracks[key].buffer)
  }));
  const result = await loader.parseAsync({
    asset:{version:'2.0'}, scenes:[{nodes:[]}], scene:0, nodes:[], animations:[clip],
    accessors: accessors.map((a,i) => ({type:a.type,count:a.count,componentType:5126,
      bufferView:i,byteOffset:tracks[i].byteOffset})),
    bufferViews: tracks.map(t => ({buffer:0, byteLength:t.buffer.byteLength}))
  }, '');
  signal?.throwIfAborted();
  const parsed = result.animations[0];
  check(parsed?.tracks.length && Number.isFinite(parsed.duration) && parsed.duration >= 0);
  return parsed;
}

export function createMotion(animation, model, associations) {
  const nodes = new Map();
  const {root, parts, center, size} = model;
  root.traverse(node => {
    const index = associations.get(node)?.nodes;
    if (index !== undefined) nodes.set(index,node);
  });
  const restCenter = center.clone(), restSize = size.clone();
  const vertex = new THREE.Vector3(), box = new THREE.Box3(), next = new THREE.Vector3();
  const total = parts.reduce((n,p) => n + p.mesh.geometry.attributes.position.count, 0);

  function bounds() {
    root.updateMatrixWorld(true);
    box.makeEmpty();
    for (const {mesh} of parts) {
      const n = mesh.geometry.attributes.position.count;
      const stride = Math.max(1, Math.floor(total/6500));
      for (let i = 0; i < n; i += stride) {
        mesh.getVertexPosition(i,vertex).applyMatrix4(mesh.matrixWorld);
        box.expandByPoint(vertex);
      }
    }
    if (!Number.isFinite(box.getSize(next).lengthSq())) throw new PreviewError('动画位置无效。');
  }

  return {names: animation.names, async load(index,signal) {
    if (total > 400_000) throw new PreviewError('此网格过大，仅提供静态预览。');
    const clip = await decodeClip(animation,index,nodes,signal);
    signal?.throwIfAborted();
    const mixer = new THREE.AnimationMixer(root);
    const action = mixer.clipAction(clip);
    const anchor = new THREE.Vector3();
    action.play();
    action.paused = true;
    function sample(t) {
      action.time = t;
      mixer.update(0);
      bounds();
    }
    function dispose() {
      mixer.stopAllAction();
      mixer.uncacheRoot(root);
      center.copy(restCenter);
      size.copy(restSize);
      model.radius = size.length()/2;
      root.updateMatrixWorld(true);
    }
    try {
      // Use a stable scale for the take, and follow long root motion outside
      // a small margin. A breathing cycle should not pump the camera zoom.
      size.setScalar(0);
      for (let i = 0; i < 6; i++) {
        sample(clip.duration*i/6);
        if (!i) box.getCenter(anchor);
        size.max(box.getSize(next));
      }
      if (size.length() < 1e-8) size.copy(restSize);
      size.multiplyScalar(1.06);
      model.radius = size.length()/2;
    } catch (error) { dispose(); throw error; }
    const slack = model.radius * 0.04;
    return {duration:clip.duration, dispose, apply(time) {
      sample(time);
      box.getCenter(next);
      for (const key of ['x','y','z']) {
        center[key] = THREE.MathUtils.clamp(anchor[key],next[key]-slack,next[key]+slack);
      }
    }};
  }};
}
