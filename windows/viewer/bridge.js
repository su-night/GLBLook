import { MAX_BYTES, PreviewError } from './source.js';

export const CHUNK = 4 * 1024 * 1024;
const PAGE = 128 * 1024;

// One in-flight request per preview: the native side holds a single file handle
// and a reusable scratch buffer. Shared mappings must be released after copying.
export function connect(bridge, preview, fail) {
  let pending, failure;
  function request(offset, target) {
    if (failure) throw failure;
    return new Promise((resolve, reject) => {
      pending = { target, resolve, reject };
      bridge.postMessage(`read:${offset}:${target.length}`);
    });
  }

  bridge.addEventListener('sharedbufferreceived', event => {
    const job = pending;
    pending = null;
    try {
      const shared = event.getBuffer();
      try {
        if (!job || shared.byteLength !== job.target.length) throw new PreviewError('共享数据长度不符。');
        job.target.set(new Uint8Array(shared));
      } finally { bridge.releaseBuffer(shared); }
      job.resolve();
    } catch (error) {
      if (job) job.reject(error);
      else fail(error);
    }
  });

  bridge.addEventListener('message', ({data}) => {
    if (data?.type === 'read-error') {
      failure = new PreviewError('读取动作失败，请重新打开文件。');
      pending?.reject(failure);
      pending = null;
      return;
    }
    if (data?.type !== 'source') return;
    const { size } = data;
    if (!Number.isSafeInteger(size) || size < 28 || size > MAX_BYTES) {
      fail(new PreviewError('文件大小与 GLB 2.0 格式不符。'));
      return;
    }
    let page = new Uint8Array(0), start = 0;
    // Three.js asks for many views concurrently. Allocate inside the queue,
    // never reserve the size of the original file or multiple pending images.
    let queue = Promise.resolve();
    async function range(offset, count) {
      if (!Number.isSafeInteger(offset) || !Number.isSafeInteger(count) ||
          offset < 0 || count < 1 || count > size - offset) throw new PreviewError('文件区间无效。');
      if (count > 32 && count < PAGE) {
        if (offset < start || offset + count > start + page.length) {
          start = offset;
          page = new Uint8Array(Math.min(PAGE, size - start));
          await request(start, page);
        }
        return page.buffer.slice(offset - start, offset - start + count);
      }
      const result = new Uint8Array(count);
      for (let pos = 0; pos < count; pos += CHUNK) {
        await request(offset + pos, result.subarray(pos, pos + CHUNK));
      }
      return result.buffer;
    }
    preview({size, read(offset, count) {
      const work = queue.then(() => range(offset, count));
      queue = work.then(() => undefined, () => undefined);
      return work;
    }});
  });
  bridge.postMessage('ready');
}
