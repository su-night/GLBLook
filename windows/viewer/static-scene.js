// A GLB can have hundreds of thousands of animation samplers interleaved with a
// few dozen mesh accessors. Scan the JSON grammar without allocating those
// records. Only materialize static properties and tables actually used by them.
export function staticScene(data, fail) {
  const text = new TextDecoder('utf-8', { fatal: true }).decode(data);
  const doc = Object.create(null);
  const tables = new Map();
  const seen = new Set();
  const names = [];
  let pos = 0, objects = 0, separators = 0;
  const number = /-?(?:0|[1-9]\d*)(?:\.\d+)?(?:[eE][+-]?\d+)?/y;
  const hex = /^[0-9a-fA-F]{4}$/;
  const invalid = () => fail('GLB 场景描述无效。');
  const tooLarge = () => fail('GLB 场景描述结构过于复杂。');

  function whitespace() {
    while (text[pos] === ' ' || text[pos] === '\n' || text[pos] === '\r' || text[pos] === '\t') pos++;
  }
  function take(char) {
    whitespace();
    if (text[pos] !== char) return false;
    pos++;
    return true;
  }
  function string() {
    if (text[pos++] !== '"') invalid();
    while (pos < text.length) {
      const c = text.charCodeAt(pos++);
      if (c === 34) return;
      if (c < 32) invalid();
      if (c !== 92) continue;
      const escape = text[pos++];
      if (escape === 'u') {
        if (!hex.test(text.slice(pos, pos+4))) invalid();
        pos += 4;
      } else if (!'"\\/bfnrt'.includes(escape)) invalid();
    }
    invalid();
  }
  // keep determines whether a value consumes the decoded scene's memory
  // budget. Skipped values still undergo syntax and depth validation.
  function value(depth, keep, clip = -1) {
    if (depth > 512) tooLarge();
    whitespace();
    const c = text[pos];
    if (c === '{' || c === '[') {
      const object = c === '{';
      if (keep && object && ++objects > 100_000) tooLarge();
      pos++;
      const end = object ? '}' : ']';
      if (take(end)) return;
      for (;;) {
        let label = false;
        if (object) {
          whitespace();
          const start = pos;
          string();
          label = clip >= 0 && pos - start < 64 && JSON.parse(text.slice(start,pos)) === 'name';
          if (!take(':')) invalid();
        }
        whitespace();
        const start = pos;
        value(depth+1, keep);
        if (label && text[start] === '"' && pos - start <= 2048) {
          const name = JSON.parse(text.slice(start,pos)).trim();
          if (name) names[clip] = name;
        }
        if (take(end)) return;
        if (!take(',')) invalid();
        if (keep && ++separators > 2_000_000) tooLarge();
      }
    }
    if (c === '"') return string();
    if (text.startsWith('true',pos) || text.startsWith('null',pos)) { pos += 4; return; }
    if (text.startsWith('false',pos)) { pos += 5; return; }
    number.lastIndex = pos;
    if (!number.test(text)) invalid();
    pos = number.lastIndex;
  }

  if (!take('{') || take('}')) invalid();
  do {
    whitespace();
    const keyStart = pos;
    string();
    const key = JSON.parse(text.slice(keyStart,pos));
    if (seen.has(key) || !take(':')) invalid();
    seen.add(key);
    if (seen.size > 4096) tooLarge();
    whitespace();
    const start = pos;
    if (key === 'animations' || key === 'accessors' || key === 'bufferViews') {
      if (!take('[')) invalid();
      // Keep offsets, not parsed sampler objects. Resolving a selected action
      // is then proportional to its own size, even at the end of a large table.
      const offsets = [];
      tables.set(key, offsets);
      if (!take(']')) {
        do {
          whitespace();
          const animated = key === 'animations';
          if (animated && names.length >= 4096) { value(2,false); continue; }
          if (offsets.length >= 1_000_000) tooLarge();
          offsets.push(pos);
          if (animated) names.push('动作 ' + offsets.length);
          value(2, false, animated ? offsets.length - 1 : -1);
        } while (take(','));
        if (!take(']')) invalid();
      }
    } else {
      value(1, true);
      doc[key] = JSON.parse(text.slice(start,pos));
    }
  } while (take(','));
  if (!take('}')) invalid();
  whitespace();
  if (pos !== text.length) invalid();

  // Re-index references before handing the document to Three.js. Never use
  // an untrusted original ID to allocate an array or as an array length.
  function table(name) {
    const ids = new Map();
    function link(holder, field) {
      const id = holder[field];
      if (!Number.isSafeInteger(id) || id < 0) invalid();
      if (!ids.has(id)) {
        if (ids.size >= 50_000) tooLarge();
        ids.set(id, ids.size);
      }
      holder[field] = ids.get(id);
    }
    function resolve() {
      const selected = [];
      for (const [id, target] of ids) selected[target] = record(name, id);
      return selected;
    }
    return {link,resolve};
  }
  function record(name, id) {
    const start = tables.get(name)?.[id];
    if (!Number.isSafeInteger(id) || id < 0 || start === undefined || text[start] !== '{')
      fail('模型中的资源索引超出范围。');
    pos = start;
    value(2, true);
    return JSON.parse(text.slice(start,pos));
  }

  const accessors = table('accessors'), views = table('bufferViews');
  for (const mesh of doc.meshes ?? []) {
    for (const part of mesh.primitives) {
      if (part.indices !== undefined) accessors.link(part,'indices');
      for (const key of Object.keys(part.attributes)) accessors.link(part.attributes,key);
      for (const target of part.targets ?? []) {
        for (const key of Object.keys(target)) accessors.link(target,key);
      }
    }
  }
  for (const skin of doc.skins ?? []) {
    if (skin.inverseBindMatrices !== undefined) accessors.link(skin,'inverseBindMatrices');
  }
  doc.accessors = accessors.resolve();
  for (const accessor of doc.accessors) {
    if (accessor.bufferView !== undefined) views.link(accessor,'bufferView');
  }
  for (const image of doc.images ?? []) {
    if (image.bufferView !== undefined) views.link(image,'bufferView');
  }
  doc.bufferViews = views.resolve();
  function action(index) {
    objects = separators = 0;
    const clip = record('animations',index);
    if (!Array.isArray(clip.channels) || !Array.isArray(clip.samplers) ||
        clip.channels.length > 8192 || clip.samplers.length > 8192) tooLarge();
    const samples = table('accessors'), ranges = table('bufferViews');
    for (const sampler of clip.samplers) {
      samples.link(sampler,'input');
      samples.link(sampler,'output');
    }
    const accessors = samples.resolve();
    for (const accessor of accessors) ranges.link(accessor,'bufferView');
    return { clip, accessors, bufferViews: ranges.resolve() };
  }
  return { doc, names, action: names.length ? action : null };
}
