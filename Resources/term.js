'use strict';

hterm.defaultStorage = new lib.Storage.Memory();

window.fontSizeDetectionMethod = 'canvas';

function _postMessage(op, data) {
  window.webkit.messageHandlers.interOp.postMessage({op, data});
}

hterm.notify = function(params) {
  var def = (curr, fallback) => curr !== undefined ? curr : fallback;
  if (params === undefined || params === null) {
    params = {};
  }


  var title = def(params.title, window.document.title);
  if (!title)
    title = 'hterm';

  _postMessage('notify', {title, body: params.body})
}

hterm.Terminal.prototype.ringBell = function() {
  // Blink cursor on BEL character
  this.cursorNode_.style.backgroundColor = this.scrollPort_.getForegroundColor();
    
  setTimeout(() => this.restyleCursor_(), 200);
  
  _postMessage('ring-bell', null);
};

// ---- OSC 7501 Program Status (spec rev 0.4) ----------------------------
// https://www.superlogical.com/rex/docs/build/program-status
// A program reports what it is doing: ESC ] 7501 ; state=blocked:kind=
// permission:app=claude:msg=<base64> ST. This block is shared verbatim by
// Wink (Resources/wink.js) and Blink (Resources/term.js); only
// the install() call after it differs. It keeps one terminal's records and
// posts the most urgent one, plus whether this report should notify.
const ProgramStatus = (() => {
  const STATES = ['idle', 'working', 'done', 'blocked', 'error'];
  const KINDS = ['permission', 'question', 'auth'];
  const QUERY_REPLY = '\x1b]7501;?:states=' + STATES.join(',') +
      ':kinds=' + KINDS.join(',') + '\x1b\\';
  const VALUE = /^[A-Za-z0-9_.,+/=-]*$/;
  const SEGMENT = /^[A-Za-z0-9_.+-]{1,32}$/;
  const MAX_RECORDS = 256;
  const RANK = {blocked: 5, error: 4, working: 3, done: 2, idle: 1};
  const NOTIFY = ['blocked', 'done', 'error'];
  const CONTROL = /[\u0000-\u001f\u007f-\u009f]/;
  // Bidi overrides and isolates could disguise the text; drop them.
  const BIDI = /[؜‎‏‪-‮⁦-⁩]/g;

  // base64 UTF-8 (padding optional). Null if malformed, too long, or
  // carrying control characters: the spec discards the whole report then.
  function decodeText(value, maxEncoded, maxDecoded) {
    if (value.length > maxEncoded || !/^[A-Za-z0-9+/]*={0,2}$/.test(value)) return null;
    let s = value.replace(/=+$/, '');
    if (s.length % 4 === 1) return null;
    s += '='.repeat((4 - s.length % 4) % 4);
    let text;
    try {
      const bytes = Uint8Array.from(atob(s), (c) => c.charCodeAt(0));
      if (bytes.length > maxDecoded) return null;
      text = new TextDecoder('utf-8', {fatal: true}).decode(bytes);
    } catch (e) {
      return null;
    }
    return CONTROL.test(text) ? null : text.replace(BIDI, '');
  }

  // One report, or null when the spec says to ignore it.
  function parse(s) {
    if (s.length > 4096) return null;
    const pairs = {};
    for (const part of s.split(':')) {
      const eq = part.indexOf('=');
      if (eq < 0) continue;
      const key = part.slice(0, eq).trim();
      const value = part.slice(eq + 1).trim();
      if (!key || key.length > 16 || !VALUE.test(value)) continue; // malformed pair
      pairs[key] = value; // the last repeat wins
    }
    const state = pairs.state;
    if (state !== 'clear' && !STATES.includes(state)) return null;
    let id = ''; // root
    if ('id' in pairs) {
      const segments = pairs.id.split('/');
      if (pairs.id.length > 128 || segments.length > 8 ||
          !segments.every((x) => SEGMENT.test(x))) return null;
      id = pairs.id;
    }
    const r = {id, state};
    if (state === 'clear') return r;
    if (state === 'blocked' && KINDS.includes(pairs.kind)) r.kind = pairs.kind;
    if ((state === 'working' || state === 'blocked') && /^\d{1,3}$/.test(pairs.progress || '')) {
      const p = Number(pairs.progress);
      if (p <= 100) r.progress = p;
    }
    if (pairs.app && SEGMENT.test(pairs.app)) r.app = pairs.app; // invalid = absent
    for (const [key, maxEncoded, maxDecoded] of [['title', 256, 192], ['msg', 2732, 2048]]) {
      if (!(key in pairs)) continue;
      const text = decodeText(pairs[key], maxEncoded, maxDecoded);
      if (text === null) return null;
      r[key] = text;
    }
    return r;
  }

  // One terminal's records. Map order is update order, oldest first, so
  // eviction drops the least recently updated record.
  class Records {
    constructor() { this.map = new Map(); }

    get size() { return this.map.size; }

    // Applies a report and says whether it should notify: a record entering
    // blocked, done or error, or blocked on something else.
    apply(r) {
      if (r.state === 'clear') {
        this.clear(r.id);
        return false;
      }
      const before = this.map.get(r.id);
      this.map.delete(r.id); // a report replaces its record completely
      this.map.set(r.id, r);
      if (this.map.size > MAX_RECORDS) this.map.delete(this.map.keys().next().value);
      return NOTIFY.includes(r.state) &&
          (!before || before.state !== r.state || before.kind !== r.kind);
    }

    // Removes a record and its children; no id removes everything.
    clear(id) {
      if (!id) return this.map.clear();
      for (const key of [...this.map.keys()]) {
        if (key === id || key.startsWith(id + '/')) this.map.delete(key);
      }
    }

    // A new shell prompt (OSC 133;A) ends working and blocked records.
    prompt() {
      let changed = false;
      for (const [key, r] of [...this.map]) {
        if (r.state === 'working' || r.state === 'blocked') {
          this.map.delete(key);
          changed = true;
        }
      }
      return changed;
    }

    // app is inherited from the nearest ancestor that has one.
    app(id) {
      for (let p = id; ;) {
        const r = this.map.get(p);
        if (r && r.app) return r.app;
        if (!p) return undefined;
        const slash = p.lastIndexOf('/');
        p = slash < 0 ? '' : p.slice(0, slash);
      }
    }

    // The most urgent record (most recently updated on ties), or null.
    summary() {
      let best = null;
      for (const r of this.map.values()) {
        if (!best || RANK[r.state] >= RANK[best.state]) best = r;
      }
      if (!best) return null;
      const out = Object.assign({}, best, {count: this.map.size});
      const app = this.app(best.id);
      if (app) out.app = app;
      return out;
    }
  }

  // Installs the handlers. post(summary, notify) gets the terminal's most
  // urgent record (null once there are none) after every change.
  function install(post) {
    const records = (terminal) => terminal.programStatus_ ||
        (terminal.programStatus_ = new Records());

    hterm.VT.OSC['7501'] = function(parseState) {
      const s = parseState.args[0] || '';
      const terminal = this.terminal;
      if (s.trim() === '?') {
        // Answered synchronously, so it precedes any DA1 reply the program
        // asked for right after: that ordering is the feature test.
        terminal.io.sendString(QUERY_REPLY);
        return;
      }
      const r = parse(s);
      if (!r) return;
      const recs = records(terminal);
      const hadAny = recs.size > 0;
      const notify = recs.apply(r);
      if (hadAny || recs.size > 0) post(recs.summary(), notify);
    };

    // Shell integration prompt marks. Only 133;A matters here; hterm
    // ignored all of 133 before, so the rest stays ignored.
    const osc133 = hterm.VT.OSC['133'];
    hterm.VT.OSC['133'] = function(parseState) {
      if (osc133) osc133.call(this, parseState);
      const recs = this.terminal.programStatus_;
      if (/^A(;|$)/.test(parseState.args[0] || '') && recs && recs.prompt()) {
        post(recs.summary(), false);
      }
    };

    // RIS (ESC c) removes every record; DECSTR doesn't reset the terminal.
    const reset = hterm.Terminal.prototype.reset;
    hterm.Terminal.prototype.reset = function() {
      reset.apply(this, arguments);
      if (this.programStatus_ && this.programStatus_.size > 0) {
        this.programStatus_.clear('');
        post(null, false);
      }
    };
  }

  return {parse, Records, install, QUERY_REPLY};
})();
// ---- end OSC 7501 ---------------------------------------------------------

// Blink shows the most urgent record in the HUD and notifies from the native
// side (TermController.viewProgramStatus).
ProgramStatus.install((summary, notify) => _postMessage('program-status', {summary, notify}));

// This hterm copies its handler tables into a private map when it loads, so
// handlers added afterwards (the two above) are only reached through here.
(() => {
  const late = {OSC: ['7501', '133']};
  const dispatch = hterm.VT.prototype.dispatch;
  hterm.VT.prototype.dispatch = function(type, code, parseState) {
    if (late[type] && late[type].includes(code)) {
      return hterm.VT[type][code].call(this, parseState, code);
    }
    return dispatch.call(this, type, code, parseState);
  };
})();

hterm.Terminal.prototype.copyStringToClipboard = function(content) {
  if (this.prefs_.get('enable-clipboard-notice')) {
    setTimeout(this.showOverlay.bind(this, hterm.notifyCopyMessage, 500), 200);
  }

  document.getSelection().removeAllRanges();
  _postMessage('copy', {content});
};

document.addEventListener('selectionchange', function() {
  _postMessage('selectionchange', term_getCurrentSelection());
});

hterm.Terminal.IO.prototype.sendString = function(string) {
  _postMessage('sendString', {string});
};

hterm.msg = function() {}; // TODO: show messages

function _colorComponents(colorStr) {
  if (!colorStr) {
    return [0, 0, 0]; // Default is black
  }

  return colorStr
    .replace(/[^0-9,]/g, '')
    .split(',')
    .map(s => parseInt(s));
}

// Before we fully load hterm. We set options here.
var _prefs = new hterm.PreferenceManager('blink');
var t = {prefs_: _prefs}; // <- `t` will become actual hterm instance after decorate.

function term_set(key, value) {
  _prefs.set(key, value);
}

function term_get(key) {
  return _prefs.get(key);
}

function term_setupDefaults() {
  term_set('copy-on-select', false);
  term_set('audible-bell-sound', '');
  term_set('receive-encoding', 'raw'); // we are UTF8
  term_set('allow-images-inline', true); // need to make it work
  term_set('scroll-wheel-may-send-arrow-keys', true)
}

function term_processKB(str) {
  if (!t.prompt) {
    return;
  }
  if (str) {
    t.prompt.processInput(str);
  }
}

function term_displayInput(str, display) {
  if (!t || !t.accessibilityReader_) {
    return;
  }
  
  t.accessibilityReader_.hasUserGesture = true;
  
  if (!display) {
    return;
  }
  
  if (str && !t.prompt._secure) {
    window.KeystrokeVisualizer.processInput(str);
  }
}


function term_setup(accessibilityEnabled) {
  t = new hterm.Terminal('blink');

  t.onTerminalReady = function() {
    window.installKB(t, t.scrollPort_.screen_);
    term_setAutoCarriageReturn(true);
    term_setClipboardWrite(false);

    t.setCursorVisible(true);
    t.io.onTerminalResize = function(cols, rows) {
      _postMessage('sigwinch', {cols, rows});
      if (t.prompt) {
        t.prompt.resize();
      }
    };

    var size = {
      cols: t.screenSize.width,
      rows: t.screenSize.height,
    };
    
    document.body.style.backgroundColor =
      t.scrollPort_.screen_.style.backgroundColor;
    var bgColor = _colorComponents(t.scrollPort_.screen_.style.backgroundColor);
    
    t.keyboard.characterEncoding = 'raw'; // we are UTF8. Fix for #507
    t.uninstallKeyboard();
    
    _postMessage('terminalReady', {size, bgColor});

    if (window.KeystrokeVisualizer) {
      window.KeystrokeVisualizer.enable();
    }
    t.setAccessibilityEnabled(accessibilityEnabled);
  };

  t.decorate(document.getElementById('terminal'));
}

function term_init(accessibilityEnabled, lockdownMode) {
  term_setupDefaults();
  try {
    applyUserSettings();
    //    var bgColor = term_get('background-color');
    //    document.body.style.backgroundColor = bgColor;
    //    document.body.parentNode.style.backgroundColor = bgColor;
    if (lockdownMode) {
      term_setup(accessibilityEnabled);
    } else {
      waitForFontFamily(term_setup);
    }
  } catch (e) {
    _postMessage('alert', {
      title: 'Error',
      message:
        'Failed to setup theme. Please check syntax of your theme.\n' +
        e.toString(),
    });
    term_setup(accessibilityEnabled);
  }
}

var _requestId = 0;
var _requestsMap = {};

class ApiRequest {
  constructor(name, request) {
    this.id = _requestId++;
    request.id = this.id;
    var self = this;
    this.promise = new Promise(function(resolve, reject) {
        self.resolve = resolve;
        self.reject = reject;
    });
    _requestsMap[this.id] = self
    _postMessage("api", {name, request: JSON.stringify(request)} );
    
    this.then = this.promise.then.bind(this.promise);
    this.catch = this.promise.catch.bind(this.promise);
  }
  
  cancel() {
    this.resolve(null);
    delete _requestsMap[this.id];
  }
}

function term_apiRequest(name, request) {
  return new ApiRequest(name, request)
}

function term_apiResponse(name, response) {
  var res = JSON.parse(response);
  var req = _requestsMap[res.requestId];
  if (!req) {
    return;
  }
  delete _requestsMap[req.id];
  req.resolve(res)
}


window.term_apiRequest = term_apiRequest;
window.term_apiResponse = term_apiResponse;

function term_write(data) {
  t.interpret(data);
}

function term_paste(str) {
  t.onPaste_({text: str || ''});
}

var _utf8TextDecoder = new TextDecoder('utf8');
function term_write_b64(b64str) {
  var bytes = base64js.toByteArray(b64str); // b64_to_uint8_array(b64str);
  var data = _utf8TextDecoder.decode(bytes);
  t.interpret(data);
};

function b64_to_uint8_array(b64Str) {
  var s = atob(b64Str);
  var len = s.length;
  var res = new Uint8Array(len);
  for (var i = 0; i < len; i++) {
    res[i] = s.charCodeAt(i);
  }
  return res;
}

function term_clear() {
  t.clear();
}

function term_reset() {
  t.reset();
}

function term_focus() {
  t.onFocusChange__(true);
}

function term_blur() {
  t.onFocusChange__(false);
}

// Cmd + secondary click is reported to the terminal instead.
document.addEventListener('contextmenu', function(e) {
  if (e.metaKey) {
    e.preventDefault();
  }
}, true);

function _setTermCoordinates(event, x, y) {
  // One based row/column stored on the mouse event.
  var ty = (y / t.scrollPort_.characterSize.height | 0) + 1;
  var tx = (x / t.scrollPort_.characterSize.width | 0) + 1;
//  console.log(`x:${x},y: ${y}, col:${tx}, row:${ty}`);
  var size = t.screenSize;
  event.terminalRow = Math.min(Math.max(ty, 1), size.height);
  event.terminalColumn = Math.min(Math.max(tx, 1), size.width);
}

function term_reportMouseClick(x, y, buttons, display) {
  if (!t.prompt) {
    return;
  }

  var event = new MouseEvent('mousedown', {buttons});
  _setTermCoordinates(event, x, y);
  if (!t.prompt.processMouseClick(event)) {
    term_reportMouseEvent('mousedown', x, y, 1);
    term_reportMouseEvent('mouseup', x, y, 0);
  }
                                  
  if (display) {
     term_displayInput("👆", display);
  }
}

function term_reportMouseEvent(name, x, y, buttons, button) {
  if (!t.prompt) {
    return;
  }

  var event = new MouseEvent(name, {buttons, button: button || 0});
  _setTermCoordinates(event, x, y);
  t.onMouse(event);
}

function term_reportWheelEvent(name, x, y, deltaX, deltaY) {
  if (!t.prompt) {
    return;
  }

  var event = new WheelEvent(name, {clientX: x, clientY: y, deltaX, deltaY});
  t.onMouse_Blink(event);
}

function term_setWidth(cols) {
  t.setWidth(cols);
}

function term_increaseFontSize() {
  var size = t.getFontSize();
  term_setFontSize(size + 1 + 'px');
}

function term_decreaseFontSize() {
  var size = t.getFontSize();
  term_setFontSize(size - 1 + 'px');
}

function term_resetFontSize() {
  term_setFontSize();
}

function term_scale(scale) {
  var minScale = 0.3;
  var maxScale = 3.0;
  scale = Math.max(minScale, Math.min(maxScale, scale));
  var fontSize = t.getFontSize();
  var newFontSize = Math.round(fontSize * scale);
  if (fontSize == newFontSize) {
    return;
  }
  term_setFontSize(newFontSize);
}

function term_setFontSize(size) {
  term_set('font-size', size);
  _postMessage('fontSizeChanged', {size: parseInt(size)});
}

function term_setFontFamily(name, fontSizeDetectionMethod) {
  window.fontSizeDetectionMethod = fontSizeDetectionMethod;
  term_set('font-family', name + ', "Pragmata Pro Mono"');
}

function term_setClipboardWrite(state) {
  if (state === false) {
    t.vt.enableClipboardWrite = false;
  } else {
    t.vt.enableClipboardWrite = true;
  }
}

function term_appendUserCss(css) {
  var style = document.createElement('style');

  style.type = 'text/css';
  style.appendChild(document.createTextNode(css));

  document.head.appendChild(style);
}

function term_loadFontFromCss(url, name) {
  WebFont.load({
    custom: {
      families: [name],
      urls: [url],
    },
    active: function() {
      t.syncFontFamily();
    },
  });
  term_setFontFamily(name);
}

function term_getCurrentSelection() {
  const selection = document.getSelection();
    if (!selection || selection.rangeCount === 0 || selection.type === 'Caret') {
    return {base: '', offset: 0, text: ''};
  }

  const r = selection.getRangeAt(0).getBoundingClientRect();

  const rect = `{{${r.x}, ${r.y}},{${r.width},${r.height}}}`;

  let text;
  try {
    text = t.getSelectionText();
  } catch (e) {
    text = null;
  }

  return {
    base: selection.baseNode.textContent,
    offset: selection.baseOffset,
    text: text || selection.toString(),
    rect,
  };
}

function _modifySelectionByLine(direction) {
  var selection = document.getSelection();
  var fNode = selection.focusNode;
  var fOffset = selection.focusOffset;
  var aNode = selection.anchorNode;
  var aOffset = selection.anchorOffset;

  var dy =
    direction === 'left'
      ? -t.scrollPort_.characterSize.height
      : t.scrollPort_.characterSize.height;
  var dx = t.scrollPort_.characterSize.width;
  var range = selection.getRangeAt(0);

  var topLeft = true;
  if (fNode === aNode) {
    topLeft = fOffset < aOffset;
  } else {
    topLeft = range.compareNode(selection.focusNode) !== Range.NODE_AFTER;
  }

  if (topLeft) {
    // top left
    var rect = _filteredRects(range)[0];
    var point = {x: rect.left, y: rect.top + Math.abs(dy) * 0.5};
    var newRange = document.caretRangeFromPoint(point.x, point.y + dy);
    if (!newRange) {
      selection.modify('extend', direction, 'line');
    } else {
      if (newRange.startContainer.textContent.length <= newRange.startOffset) {
        if (
          newRange.startContainer.nodeName === 'X-ROW' &&
          newRange.startOffset === 0
        ) {
          selection.setBaseAndExtent(
            aNode,
            aOffset,
            newRange.startContainer,
            newRange.startOffset,
          );
          selection.modify('extend', 'left', 'character');
        } else {
          selection.setBaseAndExtent(
            aNode,
            aOffset,
            newRange.startContainer,
            Math.max(newRange.startOffset - 1, 0),
          );
        }
      } else {
        selection.setBaseAndExtent(
          aNode,
          aOffset,
          newRange.startContainer,
          newRange.startOffset,
        );
      }
    }
  } else {
    // bottom right
    var rects = _filteredRects(range);
    var rect = rects[rects.length - 1];
    var point = {x: rect.right, y: rect.bottom - Math.abs(dy) * 0.5};
    var newRange = document.caretRangeFromPoint(point.x, point.y + dy);
    if (newRange == null) {
      point.x -= dx * 0.5;
    }
    newRange = document.caretRangeFromPoint(point.x, point.y + dy);
    selection.setBaseAndExtent(
      aNode,
      aOffset,
      newRange.startContainer,
      newRange.startOffset,
    );
  }
}

function _filteredRects(range) {
  var res = [];
  var rects = range.getClientRects();
  for (var i = 0; i < rects.length; i++) {
    var r = rects[i];
    if (r.width > 0) {
      res.push(r);
    }
  }
  return res;
}

function term_modifySelection(direction, granularity) {
  var selection = document.getSelection();
  if (!selection || selection.rangeCount === 0) {
    return;
  }

  var fNode = selection.focusNode;
  var fOffset = selection.focusOffset;
  var aNode = selection.anchorNode;
  var aOffset = selection.anchorOffset;

  if (granularity === 'line') {
    _modifySelectionByLine(direction);
    if (selection.isCollapsed) {
      selection.setBaseAndExtent(fNode, fOffset, aNode, aOffset);
      _modifySelectionByLine(direction);
    }

    return;
  }

  selection.modify('extend', direction, granularity);

  // we collapse selection, so swap direction and rerun modification again
  if (selection.isCollapsed) {
    selection.setBaseAndExtent(fNode, fOffset, aNode, aOffset);
    selection.modify('extend', direction, granularity);
  }
}

function term_modifySideSelection() {
  var selection = document.getSelection();
  if (!selection || selection.rangeCount === 0) {
    return;
  }

  selection.setBaseAndExtent(
    selection.focusNode,
    selection.focusOffset,
    selection.anchorNode,
    selection.anchorOffset,
  );
}

function term_cleanSelection() {
  document.getSelection().removeAllRanges();
}

function waitForFontFamily(callback) {
  const fontFamily = term_get('font-family');
  if (!fontFamily) {
    return callback();
  }

  const families = fontFamily.split(/\s*,\s*/);

  WebFont.load({
    custom: {families},
    active: callback,
    inactive: callback,
  });
}

function term_applySexyTheme(theme) {
  term_set('color-palette-overrides', theme.color);
  term_set('foreground-color', theme.foreground);
  term_set('background-color', theme.background);
}

function term_setAutoCarriageReturn(state) {
  t.setAutoCarriageReturn(state);
}

function term_restore() {
  t.primaryScreen_.textAttributes.reset();
  t.setVTScrollRegion(null, null);
  t.setCursorVisible(true);
}
