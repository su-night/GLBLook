import * as THREE from 'three';
import { GLTFLoader } from 'three/addons/loaders/GLTFLoader.js';
import { PreviewError, openGLB } from './source.js';
import { createMotion } from './motion.js';

const filters = {
  9728: THREE.NearestFilter, 9729: THREE.LinearFilter,
  9984: THREE.NearestMipmapNearestFilter, 9985: THREE.LinearMipmapNearestFilter,
  9986: THREE.NearestMipmapLinearFilter, 9987: THREE.LinearMipmapLinearFilter
};
const wrapping = { 33071: THREE.ClampToEdgeWrapping, 33648: THREE.MirroredRepeatWrapping };

function localAssets(parser, file) {
  const cache = new Map();
  let queue = Promise.resolve();
  async function decode(id) {
    const image = await file.loadImage(id);
    if (!image) return null;
    const blob = new Blob([image.data], { type: image.mime });
    const bitmap = await createImageBitmap(blob, image.options);
    const texture = new THREE.Texture(bitmap);
    texture.flipY = false;
    texture.needsUpdate = true;
    return texture;
  }
  return {
    name: 'GLBLook',
    loadBufferView: file.loadBufferView,
    async loadTexture(index) {
      const def = file.doc.textures[index];
      const id = def.source;
      // Decoding one image at a time keeps transient PNG/bitmap allocations bounded.
      if (!cache.has(id)) {
        const work = queue.then(() => decode(id));
        cache.set(id, work);
        queue = work.then(() => undefined, () => undefined);
      }
      const source = await cache.get(id);
      if (!source) return null;
      const texture = source.clone();
      const sampler = file.doc.samplers?.[def.sampler] ?? {};
      texture.name = def.name || file.doc.images[id].name || '';
      texture.magFilter = filters[sampler.magFilter] ?? THREE.LinearFilter;
      texture.minFilter = filters[sampler.minFilter] ?? THREE.LinearMipmapLinearFilter;
      texture.wrapS = wrapping[sampler.wrapS] ?? THREE.RepeatWrapping;
      texture.wrapT = wrapping[sampler.wrapT] ?? THREE.RepeatWrapping;
      texture.generateMipmaps = ![THREE.NearestFilter, THREE.LinearFilter].includes(texture.minFilter);
      parser.associations.set(texture, { textures: index });
      return texture;
    }
  };
}

export async function loadModel(input) {
  const file = await openGLB(input);
  const { doc, special, images, stats } = file;
  const manager = new THREE.LoadingManager();
  manager.setURLModifier(() => { throw new PreviewError('不允许读取外部资源。'); });
  const loader = new GLTFLoader(manager);
  // Resolve the embedded WebP source here so built-in texture extensions cannot
  // bypass the bounded decoder or request the entire binary buffer.
  for (const texture of doc.textures ?? []) {
    texture.source = texture.extensions?.EXT_texture_webp?.source ?? texture.source;
    delete texture.extensions;
  }
  for (const node of doc.nodes) {
    if (node.extensions) delete node.extensions.KHR_lights_punctual;
  }
  loader.register(parser => localAssets(parser, file));
  const gltf = await loader.parseAsync(doc, '');
  const parts = [];
  let triangles = 0;
  gltf.scene.traverse(mesh => {
    if (!mesh.isMesh) return;
    const m = mesh.material;
    if (doc.asset.generator?.includes('OpenGacha') && m.name === 'MAT_HairShadow' &&
        !m.map && !mesh.geometry.attributes.uv) {
      mesh.visible = false;
      return;
    }
    if (file.animation) mesh.frustumCulled = false;
    if (special) {
      // This exporter stores shading masks, not display colors, in COLOR_0.
      m.vertexColors = false;
      if (m.name.includes('_hair') && !m.name.includes('shadow')) {
        m.transparent = false;
        m.depthWrite = true;
        m.alphaTest = 0.5;
      } else if (m.name === 'girl007_body02_inst') {
        m.transparent = true;
        m.depthWrite = false;
        m.alphaTest = 0;
      }
    }
    mesh.castShadow = !m.transparent;
    mesh.receiveShadow = true;
    triangles += (mesh.geometry.index ?? mesh.geometry.attributes.position).count / 3;
    const shared = { side: m.side, transparent: m.transparent, opacity: m.opacity,
      depthWrite: m.depthWrite, alphaTest: m.alphaTest };
    const color = new THREE.MeshBasicMaterial({ ...shared, map: m.map, color: m.color,
      vertexColors: m.vertexColors });
    const clay = new THREE.MeshStandardMaterial({ ...shared, color: 0xc8d2df,
      roughness: 0.6, normalMap: m.normalMap ?? null, alphaMap: m.alphaMap ?? null });
    parts.push({ mesh, material: m, color, clay });
  });
  const model = { root: gltf.scene, scenes: gltf.scenes, parts, special, images, stats,
    triangles: Math.round(triangles) };
  const bounds = new THREE.Box3().setFromObject(model.root, true);
  model.center = bounds.getCenter(new THREE.Vector3());
  model.size = bounds.getSize(new THREE.Vector3());
  model.radius = model.size.length() * 0.5;
  if (!parts.length || !Number.isFinite(model.radius) || model.radius <= 0) {
    release(model);
    throw new PreviewError('场景中没有可见的三角网格。');
  }
  if (file.animation) model.motion = createMotion(file.animation, model, gltf.parser.associations);
  return model;
}

export function release(model) {
  if (!model) return;
  const resources = new Set();
  for (const { mesh, material, color, clay } of model.parts) {
    mesh.material = material;
    resources.add(color);
    resources.add(clay);
  }
  for (const scene of model.scenes) {
    scene.traverse(object => {
      if (object.geometry) resources.add(object.geometry);
      if (object.skeleton) resources.add(object.skeleton);
      if (object.material) {
        resources.add(object.material);
        for (const value of Object.values(object.material)) {
          if (value?.isTexture) {
            resources.add(value);
            if (value.image?.close) resources.add(value.image);
          }
        }
      }
    });
  }
  for (const resource of resources) {
    resource.dispose?.();
    resource.close?.();
  }
}

const presets = {
  soft: { key: [-0.53,0.62,0.92], color: 0xfffbf7, power: 2.65, sky: 1.72, rim: 0xb1dafa, edge: 1.55 },
  warm: { key: [0.82,0.54,0.55], color: 0xffc68d, power: 3.85, sky: 1.38, rim: 0xffb878, edge: 2.20 },
  rim: { key: [-0.82,0.28,0.51], color: 0xffece5, power: 3.25, sky: 1.12, rim: 0x61c4ff, edge: 4.50 }
};

export class Stage {
  constructor(canvas) {
    const context = canvas.getContext('webgl2', { antialias: true, alpha: true });
    if (!context) throw new PreviewError('无法启动 WebGL 2，请检查 WebView2 和显卡驱动。');
    this.renderer = new THREE.WebGLRenderer({ canvas, context, alpha: true, antialias: true });
    this.renderer.setPixelRatio(Math.min(window.devicePixelRatio, 2));
    this.renderer.shadowMap.type = THREE.PCFShadowMap;
    this.scene = new THREE.Scene();
    this.camera = new THREE.OrthographicCamera();
    this.sky = new THREE.HemisphereLight(0xf4f8ff, 0xc3adab);
    this.key = new THREE.DirectionalLight();
    this.key.castShadow = true;
    this.key.shadow.mapSize.set(1024,1024);
    this.key.shadow.intensity = 0.44;
    this.key.shadow.bias = -0.0003;
    this.fill = new THREE.DirectionalLight(0xcbe2ff, 0.76);
    this.rim = new THREE.DirectionalLight();
    this.scene.add(this.sky, this.key, this.fill, this.rim);
    this.wire = new THREE.MeshBasicMaterial({ wireframe: true, side: THREE.DoubleSide });
    this.depth = new THREE.MeshBasicMaterial({ side: THREE.DoubleSide, polygonOffset: true,
      polygonOffsetFactor: 1.5, polygonOffsetUnits: 1 });
  }

  setModel(model) {
    if (this.model) {
      this.scene.remove(this.model.root);
      release(this.model);
    }
    this.model = model;
    if (!model) return;
    this.scene.add(model.root);
    this.updateLights();
  }

  updateLights() {
    const { center, radius: r } = this.model;
    for (const light of [this.key, this.fill, this.rim]) {
      light.target.position.copy(center);
      light.target.updateMatrixWorld();
    }
    this.key.shadow.normalBias = 0.003 * r;
    const depth = this.key.shadow.camera;
    Object.assign(depth, { left: -r, right: r, top: r, bottom: -r, near: r, far: 5*r });
    depth.updateProjectionMatrix();
  }

  draw(pose) {
    if (!this.model) return;
    if (this.model.motion) this.updateLights();
    const { renderer, scene, camera, key, rim, fill, sky } = this;
    const { center, radius, size, parts, special } = this.model;
    const { clientWidth: w, clientHeight: h } = renderer.domElement;
    if (!w || !h) return;
    if (this.w !== w || this.h !== h) {
      this.w = w;
      this.h = h;
      renderer.setSize(w,h,false);
    }
    const { zoom, panX, panY, pitch, yaw, mode, lighting, light } = pose;
    const aspect = w/h;
    const fit = special ? Math.max(size.z/aspect,size.y) : Math.max(
      (size.x*0.972 + size.z*0.238)/aspect, size.y + 0.12*(size.z + size.x*0.24));
    const scale = (fit || radius) / (1.84 * zoom);
    Object.assign(camera, {
      left: (-1-panX)*aspect*scale, right: (1-panX)*aspect*scale,
      top: (1-panY)*scale, bottom: (-1-panY)*scale, near: radius, far: 5*radius
    });
    camera.position.setFromSphericalCoords(3*radius, Math.PI/2-pitch, yaw).add(center);
    camera.lookAt(center);
    camera.updateProjectionMatrix();

    const preset = presets[lighting];
    const side = lighting === 'warm' ? -1 : 1;
    for (const [lamp, direction] of [[key,preset.key], [rim,[side*0.94,0.49,-0.48]], [fill,[side*0.88,0.06,0.62]]]) {
      lamp.position.fromArray(direction).setLength(3*radius).applyQuaternion(camera.quaternion).add(center);
    }
    key.color.setHex(preset.color);
    key.intensity = preset.power;
    rim.color.setHex(preset.rim);
    rim.intensity = preset.edge;
    sky.intensity = preset.sky;
    renderer.shadowMap.enabled = mode === 'material' || mode === 'clay';
    if (mode === 'wire') {
      // Draw a filled depth pass first to suppress the edges of hidden faces.
      this.depth.color.setHex(light ? 0xe8f5ff : 0x0f2435);
      this.wire.color.setHex(light ? 0x215677 : 0x62c8ed);
      scene.overrideMaterial = this.depth;
      renderer.render(scene,camera);
      renderer.autoClear = false;
      scene.overrideMaterial = this.wire;
      try { renderer.render(scene,camera); }
      finally { renderer.autoClear = true; scene.overrideMaterial = null; }
    } else {
      for (const part of parts) part.mesh.material = part[mode];
      renderer.render(scene,camera);
    }
  }
}
