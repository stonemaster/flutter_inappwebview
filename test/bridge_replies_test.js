// Run with: node --test test/bridge_replies_test.js
// Exercise the scripts embedded in the platform sources, not a JS reimplementation.
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { webcrypto } = require('node:crypto');

const root = path.resolve(__dirname, '..');
const read = p => fs.readFileSync(path.join(root, p), 'utf8');
const bridge = 'flutter_inappwebview';

function source(platform) {
  if (platform === 'ios') {
    const text = read('flutter_inappwebview_ios/ios/flutter_inappwebview_ios/Sources/flutter_inappwebview_ios/PluginScriptsJS/JavaScriptBridgeJS.swift');
    const start = text.indexOf('public static func JAVASCRIPT_BRIDGE_JS_SOURCE()');
    assert.notEqual(start, -1);
    const body = text.slice(start).match(/return """([\s\S]*?)"""/);
    assert.ok(body);
    let js = body[1];
    js = js.slice(0, js.indexOf('})(window);') + '})(window);'.length);
    return js
      .replaceAll('\\(get_JAVASCRIPT_BRIDGE_NAME())', bridge)
      .replaceAll('\\(VAR_JAVASCRIPT_BRIDGE_BRIDGE_SECRET)', 'secret')
      .replaceAll('\\(WebMessageChannelJS.WEB_MESSAGE_CHANNELS_VARIABLE_NAME())', 'window._webMessageChannels')
      .replaceAll('\\(WindowIdJS.WINDOW_ID_VARIABLE_JS_SOURCE())', 'null');
  }
  const file = platform === 'android'
    ? 'flutter_inappwebview_android/android/src/main/java/com/pichillilorenzo/flutter_inappwebview_android/plugin_scripts_js/JavaScriptBridgeJS.java'
    : 'flutter_inappwebview_windows/windows/plugin_scripts_js/javascript_bridge_js.h';
  const text = read(file);
  const start = text.indexOf(platform === 'android'
    ? 'public static String JAVASCRIPT_BRIDGE_JS_SOURCE()'
    : 'static std::string JAVASCRIPT_BRIDGE_JS_SOURCE()');
  assert.notEqual(start, -1);
  let section = text.slice(start);
  if (platform === 'android') {
    const end = section.indexOf('"  " + UTIL_JS_SOURCE()');
    assert.notEqual(end, -1);
    section = section.slice(0, end);
    // Drop the opening of the unrelated utilities block.
    section = section.slice(0, section.lastIndexOf('"if (window."'));
  } else {
    section = section.slice(0, section.indexOf('static std::string PLATFORM_READY_JS_SOURCE()'));
    section = section.replace(/\\\r?\n/g, '');
  }
  section = section
    .replaceAll('get_JAVASCRIPT_BRIDGE_NAME()', JSON.stringify(bridge))
    .replaceAll('VAR_JAVASCRIPT_BRIDGE_BRIDGE_SECRET', '"secret"');
  const strings = section.match(/"(?:\\.|[^"\\])*"/g);
  assert.ok(strings);
  return strings.map(s => JSON.parse(s)).join('');
}

function environment(platform, js) {
  const messages = [];
  function makeWindow(top, injected = true) {
    let timer = 0;
    const w = {
      JSON, Array, Function, Promise, Uint8Array, Object,
      crypto: webcrypto,
      location: { origin: 'https://example.test', href: 'https://example.test/page' },
      setTimeout: () => ++timer,
    };
    w.window = w;
    w.top = top || w;
    const send = payload => messages.push(typeof payload === 'string' ? JSON.parse(payload) : (payload.body || payload));
    if (platform === 'android' && injected) w[bridge] = { _callHandler: send };
    if (platform === 'ios') w.webkit = { messageHandlers: { callHandler: { postMessage: send } } };
    if (platform === 'windows') w.chrome = { webview: { postMessage: send } };
    vm.runInNewContext(js, w, { filename: `${platform}-bridge.js` });
    return w;
  }
  return { messages, makeWindow };
}

function reply(top, key, value) {
  const entry = top[bridge][key];
  assert.ok(entry, `resolver for ${key} should exist before reply`);
  entry.resolve(value);
  delete top[bridge][key];
}

for (const platform of ['android', 'ios', 'windows']) {
  test(`${platform}: concurrent parent and sibling calls route by unique key`, async () => {
    const { messages, makeWindow } = environment(platform, source(platform));
    const top = makeWindow();
    // Exercise Android's injected child and its non-injected fallback child.
    const a = makeWindow(top);
    const b = makeWindow(top, platform !== 'android');
    const promises = [top, a, b].map((w, i) => w[bridge].callHandler('test', i));
    assert.equal(messages.length, 3);
    const keys = messages.map(m => m._callHandlerID);
    for (const key of keys) assert.match(key, /^[0-9a-f]{32}$/);
    assert.equal(new Set(keys).size, 3);
    reply(top, keys[2], 'third');
    reply(top, keys[0], 'first');
    reply(top, keys[1], 'second');
    assert.deepEqual(await Promise.all(promises), ['first', 'second', 'third']);
  });

  test(`${platform}: inaccessible top sends without a reply key`, async () => {
    const { messages, makeWindow } = environment(platform, source(platform));
    const inaccessible = new Proxy({}, { get() { throw new Error('cross-origin'); } });
    const child = makeWindow(inaccessible);
    const promise = child[bridge].callHandler('fireAndForget', 42);
    assert.equal(messages.length, 1);
    assert.equal(messages[0]._callHandlerID, '');
    assert.equal(await promise, undefined);
  });

  test(`${platform}: cancellation frees only its own resolver`, () => {
    const { messages, makeWindow } = environment(platform, source(platform));
    const top = makeWindow();
    const first = top[bridge].callHandler('first');
    const second = top[bridge].callHandler('second');
    const [a, b] = messages.map(m => m._callHandlerID);
    assert.match(a, /^[0-9a-f]{32}$/);
    assert.match(b, /^[0-9a-f]{32}$/);
    assert.notEqual(a, b);
    assert.equal(typeof first.cancel, 'function');
    first.cancel();
    assert.equal(top[bridge][a], undefined);
    assert.ok(top[bridge][b]);
    second.cancel();
  });

  test(`${platform}: a late reply from an abandoned document cannot resolve a fresh callback`, async () => {
    const { messages, makeWindow } = environment(platform, source(platform));
    const oldDocument = makeWindow();
    const abandoned = oldDocument[bridge].callHandler('old');
    const oldKey = messages[0]._callHandlerID;
    const freshDocument = makeWindow();
    const pending = freshDocument[bridge].callHandler('fresh');
    const freshKey = messages[1]._callHandlerID;
    assert.match(oldKey, /^[0-9a-f]{32}$/);
    assert.match(freshKey, /^[0-9a-f]{32}$/);
    assert.notEqual(oldKey, freshKey);
    let settled = false;
    pending.then(() => { settled = true; });
    // Native replies are guarded lookups in the current document.
    const staleSlot = freshDocument[bridge][oldKey];
    if (staleSlot != null) {
      staleSlot.resolve('stale');
      delete freshDocument[bridge][oldKey];
    }
    await Promise.resolve();
    assert.equal(settled, false);
    reply(freshDocument, freshKey, 'fresh');
    assert.equal(await pending, 'fresh');
    abandoned.cancel();
  });

  for (const mode of platform === 'android' ? ['injected', 'fallback'] : ['injected']) {
    test(`${platform}: ${mode} child cleans its reply slot on synchronous serialization error`, () => {
      const { messages, makeWindow } = environment(platform, source(platform));
      const top = makeWindow();
      const child = makeWindow(top, mode === 'injected');
      const existing = top[bridge].callHandler('existing');
      const existingKey = messages[0]._callHandlerID;
      const keys = () => Object.getOwnPropertyNames(top[bridge]).filter(k => /^[0-9a-f]{32}$/.test(k)).sort();
      const before = keys();
      assert.deepEqual(before, [existingKey]);
      const cyclic = {};
      cyclic.self = cyclic;
      assert.throws(() => child[bridge].callHandler('cyclic', cyclic), /circular|cyclic/i);
      assert.equal(messages.length, 1);
      assert.deepEqual(keys(), before);
      assert.ok(top[bridge][existingKey]);
      existing.cancel();
    });
  }
}
