// The remote desktop view: picture, toolbar and on-screen keyboard. Used by the /mobile page and by the Windows app,
// which shows the same files in its own window (Sources/DeskWindows/RtcViewer.cs).
import { Viewer, modifiers, qualities, specialKeys } from './viewer.js';

const markup = `
  <div class="viewer-bar">
    <strong id="viewer-name"></strong>
    <span id="viewer-status" role="status"></span>
    <span id="viewer-control" class="viewer-pill">仅观看</span>
    <div class="viewer-tools">
      <label class="viewer-field">清晰度 <select id="viewer-quality"></select></label>
      <button id="viewer-sound" type="button" aria-pressed="false">声音</button>
      <button id="viewer-file" type="button" hidden>发送文件</button>
      <input id="viewer-file-input" type="file" hidden>
      <button id="viewer-keyboard" type="button" aria-pressed="false" disabled>键盘</button>
      <button id="viewer-fullscreen" type="button">全屏</button>
      <button id="viewer-close" type="button" class="mobile-danger">断开</button>
    </div>
  </div>
  <video id="viewer-video" tabindex="0" autoplay muted playsinline disablepictureinpicture></video>
  <p id="viewer-hint" class="viewer-hint" aria-live="polite"></p>
  <div id="viewer-keys" class="viewer-keys" hidden>
    <input id="viewer-text" type="text" aria-label="输入到远程电脑" placeholder="在此输入，直接发送到远程电脑" autocomplete="off" autocapitalize="off" autocorrect="off" spellcheck="false">
    <div class="viewer-key-row">
      <button type="button" data-modifier="command" aria-pressed="false">⌘ / Ctrl</button>
      <button type="button" data-modifier="option" aria-pressed="false">⌥ / Alt</button>
      <button type="button" data-modifier="control" aria-pressed="false">⌃ / Win</button>
      <button type="button" data-modifier="shift" aria-pressed="false">⇧</button>
      <button type="button" data-key="escape">Esc</button>
      <button type="button" data-key="tab">Tab</button>
      <button type="button" data-key="left" aria-label="左">←</button>
      <button type="button" data-key="up" aria-label="上">↑</button>
      <button type="button" data-key="down" aria-label="下">↓</button>
      <button type="button" data-key="right" aria-label="右">→</button>
    </div>
  </div>`;

const byID = id => document.getElementById(id);

export class Panel {
  /** @param root an empty element with class "viewer"; it stays hidden while no session is open. */
  constructor(root) {
    this.root = root;
    this.viewer = null;
    root.innerHTML = markup;
    byID('viewer-quality').replaceChildren(...qualities.map((title, index) => new Option(title, String(index))));
    byID('viewer-quality').addEventListener('change', event => this.viewer?.setQuality(Number(event.target.value)));
    byID('viewer-close').addEventListener('click', () => this.viewer?.close('已断开远控连接。'));
    byID('viewer-sound').addEventListener('click', event => void this.#toggleSound(event.currentTarget));
    byID('viewer-fullscreen').hidden = !document.fullscreenEnabled;
    byID('viewer-fullscreen').addEventListener('click', () => void this.#toggleFullscreen());
    byID('viewer-keyboard').addEventListener('click', () => this.#toggleKeyboard(byID('viewer-keys').hidden));
    this.#bindKeyboard();
    this.#bindFiles();
  }

  get open() { return this.viewer !== null; }

  /** Shows one session. `onEnd(message or null)` runs once, after the panel has closed. */
  show({ api, lease, stun, name, fileMB, onEnd }) {
    if (this.viewer) return;
    this.fileMB = fileMB ?? 0;
    byID('viewer-name').textContent = name || '远端设备';
    byID('viewer-status').textContent = '';
    byID('viewer-sound').setAttribute('aria-pressed', 'false');
    byID('viewer-file').hidden = !(this.fileMB > 0);
    byID('viewer-file').textContent = '发送文件';
    this.root.hidden = false;
    const viewer = new Viewer({
      video: byID('viewer-video'), api, lease, stun,
      onStatus: text => { byID('viewer-status').textContent = text; },
      onControl: allowed => {
        this.#describeControl();
        if (allowed) byID('viewer-video').focus();
      },
      onPicture: () => this.#describeControl(),
      onEnd: message => {
        this.viewer = null;
        this.root.hidden = true;
        if (document.fullscreenElement) void document.exitFullscreen().catch(() => {});
        onEnd(message);
      },
    });
    this.viewer = viewer;
    viewer.quality = Number(byID('viewer-quality').value);
    this.#describeControl();
    void viewer.run();
  }

  close() { this.viewer?.close(); }

  #hint(text) { byID('viewer-hint').textContent = text; }

  #describeControl() {
    const allowed = this.viewer?.controlled === true;
    const pill = byID('viewer-control');
    pill.textContent = allowed ? '可控制' : '仅观看';
    pill.classList.toggle('allowed', allowed);
    byID('viewer-keyboard').disabled = !allowed;
    if (!allowed) this.#toggleKeyboard(false);
    const touch = matchMedia('(pointer: coarse)').matches;
    this.#hint(!this.viewer?.pictured ? '' : !allowed
      ? '需要键鼠控制时，请在被控电脑上允许。Mac 在菜单栏点「正在共享屏幕」→「允许键鼠控制」。'
      : touch ? '轻点为单击，长按为右键，双指滑动为滚动，双击后按住可拖动。' : '');
  }

  async #toggleSound(button) {
    const enabled = button.getAttribute('aria-pressed') !== 'true';
    try {
      await this.viewer?.setSound(enabled);
      button.setAttribute('aria-pressed', String(enabled));
      this.#hint(enabled ? '没有声音时，请确认被控电脑正在播放。Mac 还需在共享菜单中打开「共享系统声音」。' : '');
    } catch {
      this.#hint('当前浏览器无法播放远程声音。');
    }
  }

  async #toggleFullscreen() {
    if (document.fullscreenElement) return document.exitFullscreen();
    await this.root.requestFullscreen();
    // Lets Esc and system shortcuts reach the remote computer where the browser supports it.
    await navigator.keyboard?.lock?.().catch(() => {});
    byID('viewer-video').focus();
  }

  #toggleKeyboard(open) {
    byID('viewer-keys').hidden = !open;
    byID('viewer-keyboard').setAttribute('aria-pressed', String(open));
    if (open) byID('viewer-text').focus();
    for (const button of this.root.querySelectorAll('[data-modifier]')) button.setAttribute('aria-pressed', 'false');
  }

  #heldModifiers() {
    let flags = 0;
    for (const button of this.root.querySelectorAll('[data-modifier][aria-pressed=true]')) {
      flags |= modifiers[button.dataset.modifier];
      button.setAttribute('aria-pressed', 'false');
    }
    return flags;
  }

  #bindKeyboard() {
    const keys = byID('viewer-keys');
    // Keep the phone keyboard open while its helper keys are used.
    keys.addEventListener('pointerdown', event => {
      if (event.target.closest('button')) event.preventDefault();
    });
    keys.addEventListener('click', event => {
      const { modifier, key } = event.target.closest('button')?.dataset ?? {};
      if (modifier) event.target.setAttribute('aria-pressed', String(event.target.getAttribute('aria-pressed') !== 'true'));
      if (key) this.viewer?.tapKey(specialKeys[key], this.#heldModifiers());
    });
    const typed = byID('viewer-text');
    const send = () => {
      const text = typed.value;
      typed.value = '';
      if (text && this.viewer && !this.viewer.type(text, this.#heldModifiers())) {
        this.#hint('网页键盘暂时只能发送英文、数字和符号。输入中文请使用远程电脑上的输入法。');
      }
    };
    typed.addEventListener('input', event => { if (!event.isComposing) send(); });
    typed.addEventListener('compositionend', send);
    typed.addEventListener('keydown', event => {
      if (event.isComposing) return;
      const key = { Enter: 'enter', Backspace: 'backspace', Tab: 'tab', Escape: 'escape' }[event.key] ??
        (event.key.startsWith('Arrow') ? event.key.slice(5).toLowerCase() : null);
      if (!key || (key === 'backspace' && typed.value)) return;
      event.preventDefault();
      this.viewer?.tapKey(specialKeys[key], this.#heldModifiers());
    });
  }

  #bindFiles() {
    const button = byID('viewer-file');
    const chooser = byID('viewer-file-input');
    button.addEventListener('click', () => {
      if (this.viewer?.files.busy) this.viewer.files.cancel();
      else chooser.click();
    });
    chooser.addEventListener('change', () => {
      const [file] = chooser.files;
      chooser.value = '';
      if (file) void this.#sendFile(file);
    });
    this.root.addEventListener('dragover', event => event.preventDefault());
    this.root.addEventListener('drop', event => {
      event.preventDefault();
      const [file] = event.dataTransfer.files;
      if (file && this.fileMB > 0) void this.#sendFile(file);
    });
  }

  async #sendFile(file) {
    const { viewer } = this;
    const button = byID('viewer-file');
    if (!viewer || viewer.files.busy) return;
    if (file.size > this.fileMB * 1_048_576) {
      this.#hint(`文件超过 ${this.fileMB} MB 上限，未发送。`);
      return;
    }
    this.#hint(`正在等待对方接收「${file.name}」…`);
    button.textContent = '取消发送';
    const done = await viewer.sendFile(file, part => {
      if (this.viewer === viewer) this.#hint(`正在发送「${file.name}」 ${Math.floor(part * 100)}%`);
    });
    if (this.viewer !== viewer) return;
    button.textContent = '发送文件';
    this.#hint(done ? `「${file.name}」已送达并通过校验。` : `「${file.name}」未发送完成。`);
  }
}
