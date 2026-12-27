import { Stage, loadModel, release } from './scene.js';
import { PreviewError } from './source.js';
import { connect } from './bridge.js';
import { attachPlayback } from './playback.js';

const get = id => document.getElementById(id);
const canvas = get('canvas');
const bridge = window.chrome?.webview;
const modes = document.querySelectorAll('[data-mode]');
let stage, serial = 0, frame = 0;
const pose = { mode: 'material', lighting: 'soft', light: false };

let disposePlayback;
function detach() {
  disposePlayback?.();
  disposePlayback = undefined;
  cancelAnimationFrame(frame);
  frame = 0;
}
window.addEventListener('pagehide', detach);

function fail(error) {
  detach();
  get('toolbar').hidden = true;
  get('info').hidden = true;
  canvas.hidden = true;
  get('status').hidden = false;
  get('status').textContent = '无法预览此模型\n' +
    (error instanceof PreviewError ? error.message : '请检查 GLB 文件是否完整、贴图是否已嵌入。');
  bridge?.postMessage('error');
}

function redraw() {
  if (frame || !stage?.model) return;
  frame = requestAnimationFrame(() => {
    frame = 0;
    try { stage.draw(pose); } catch (error) { fail(error); }
  });
}

function reset() {
  Object.assign(pose, { pitch: stage.model.special ? 0 : 0.12, yaw: stage.model.special ? Math.PI/2 : 0.24,
    zoom: 1, panX: 0, panY: 0 });
  get('zoom').textContent = '100%';
  redraw();
}

function setMode(mode) {
  pose.mode = mode;
  for (const button of modes) button.setAttribute('aria-pressed', button.dataset.mode === mode);
  get('lighting').disabled = mode === 'color' || mode === 'wire';
  redraw();
}

function magnify(factor, x = 0, y = 0) {
  const next = Math.max(0.15, Math.min(24, pose.zoom * factor));
  pose.panX = x + (pose.panX - x)*next/pose.zoom;
  pose.panY = y + (pose.panY - y)*next/pose.zoom;
  pose.zoom = next;
  get('zoom').textContent = Math.round(next*100) + '%';
  redraw();
}

get('lighting').onchange = event => { pose.lighting = event.target.value; redraw(); };
get('left').onclick = () => { pose.yaw += Math.PI/4; redraw(); };
get('right').onclick = () => { pose.yaw -= Math.PI/4; redraw(); };
get('reset').onclick = reset;
get('minus').onclick = () => magnify(0.8);
get('plus').onclick = () => magnify(1.25);
get('background').onclick = () => {
  pose.light = document.body.classList.toggle('light');
  get('background').setAttribute('aria-pressed', pose.light);
  redraw();
};
get('details').onclick = () => {
  get('info').hidden = !get('info').hidden;
  get('details').setAttribute('aria-pressed', !get('info').hidden);
};
for (const button of modes) button.onclick = () => setMode(button.dataset.mode);

let pointer;
canvas.oncontextmenu = event => event.preventDefault();
canvas.ondblclick = () => { if (stage?.model) reset(); };
canvas.onpointerdown = event => {
  if (!stage?.model || !event.isPrimary) return;
  canvas.setPointerCapture(event.pointerId);
  pointer = event;
};
canvas.onlostpointercapture = () => { pointer = null; };
canvas.onpointermove = event => {
  if (pointer?.pointerId !== event.pointerId || !event.buttons) return;
  const dx = event.clientX - pointer.clientX, dy = event.clientY - pointer.clientY;
  pointer = event;
  if (event.shiftKey || event.altKey || (event.buttons & 6)) {
    pose.panX += 2*dx/canvas.clientWidth;
    pose.panY -= 2*dy/canvas.clientHeight;
  } else {
    pose.yaw -= dx*0.009;
    pose.pitch = Math.max(-1.57,Math.min(1.57,pose.pitch + dy*0.009));
  }
  redraw();
};
canvas.addEventListener('wheel', event => {
  event.preventDefault();
  if (!stage?.model) return;
  const delta = event.deltaY * (event.deltaMode === 0 ? 0.0018 : 0.055);
  magnify(Math.exp(Math.max(-0.6, Math.min(0.6, -delta))),
    2*event.offsetX/canvas.clientWidth-1, 1-2*event.offsetY/canvas.clientHeight);
}, { passive: false });
new ResizeObserver(redraw).observe(get('viewport'));
canvas.addEventListener('webglcontextlost', () => fail(new PreviewError('图形设备连接中断，请重新打开模型。')));

async function previewGLB(buffer) {
  const id = ++serial;
  detach();
  try {
    stage ??= new Stage(canvas);
    stage.setModel(null);
    canvas.hidden = true;
    get('toolbar').hidden = get('info').hidden = true;
    get('status').textContent = '正在读取模型…';
    get('status').hidden = false;
    const model = await loadModel(buffer);
    if (id !== serial) { release(model); return false; }
    stage.setModel(model);
    const {reduced, skipped} = model.stats;
    const detail = [reduced && `已缩小 ${reduced} 张贴图`, skipped && `已跳过 ${skipped} 张超大贴图`]
      .filter(Boolean).join('，');
    get('info').textContent = [model.triangles.toLocaleString() + ' 个三角形', model.images + ' 张贴图',
      detail, '\n拖动旋转  ·  滚动缩放', 'Shift 拖动平移  ·  双击复位'].filter(Boolean).join('\n');
    get('details').title = detail || '模型信息与操作提示';
    get('info').hidden = !skipped;
    get('details').setAttribute('aria-pressed', !get('info').hidden);
    get('status').hidden = true;
    canvas.hidden = get('toolbar').hidden = false;
    pose.lighting = get('lighting').value = 'soft';
    setMode('material');
    reset();
    cancelAnimationFrame(frame);
    frame = 0;
    stage.draw(pose);
    bridge?.postMessage('loaded');
    disposePlayback = attachPlayback(model, () => stage.draw(pose), m => bridge?.postMessage(m));
    return true;
  } catch (error) {
    if (id === serial) fail(error);
    return false;
  }
}
window.previewGLB = previewGLB;
if (bridge) connect(bridge, previewGLB, fail);
