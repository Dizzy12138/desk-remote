// Operates another app's window through the accessibility interface, as a person would.
//   osascript -l JavaScript mac-ui.js press <process> <title>
//   osascript -l JavaScript mac-ui.js type  <process> <placeholder> <text>
//   osascript -l JavaScript mac-ui.js menu  <process> <title>      (an entry of its menu bar icon)
//   osascript -l JavaScript mac-ui.js enter <process>              (the default button; SwiftUI buttons have no name here)
//   osascript -l JavaScript mac-ui.js text  <process>
//   osascript -l JavaScript mac-ui.js dialog - <button>               (a question from macOS)
function run([action, name, title, text]) {
  const events = Application('System Events');
  const deadline = Date.now() + 20000;
  const get = work => { try { return work() ?? ''; } catch { return ''; } };
  const label = e => [get(() => e.name()), get(() => e.description()), get(() => e.value()),
    get(() => e.attributes.byName('AXPlaceholderValue').value())].map(String);
  const all = process => {
    const found = [];
    const walk = (element, depth) => {
      found.push(element);
      if (depth < 25) for (const child of get(() => element.uiElements()) || []) walk(child, depth + 1);
    };
    for (const window of get(() => process.windows()) || []) walk(window, 0);
    return found;
  };
  // Both ends of a connection on one computer have the same name.
  const named = () => get(() => events.processes.whose({ name })()) || [];
  if (action === 'text') {
    return named().flatMap(all).map(e => `${get(() => e.role())} ${label(e).filter(Boolean).join(' | ')}`).join('\n');
  }
  if (action === 'dialog') {
    // System questions belong to different helper processes, so look for the button everywhere.
    while (Date.now() < deadline) {
      for (const process of events.processes()) {
        const button = all(process).find(e => get(() => e.role()) === 'AXButton' && get(() => e.name()) === title);
        if (button) { const owner = process.name(); button.actions.byName('AXPress').perform(); return owner; }
      }
      delay(0.3);
    }
    throw new Error(`no dialog with "${title}"`);
  }
  let problem = 'not found';
  while (Date.now() < deadline) {
    for (const process of named()) {
      if (action === 'enter') {
        process.frontmost = true;
        delay(0.3);
        events.keyCode(36);
        return 'ok';
      }
      if (action === 'menu') {
        for (const bar of get(() => process.menuBars()) || []) {
          for (const icon of get(() => bar.menuBarItems()) || []) {
            const item = (get(() => icon.menus[0].menuItems()) || []).find(e => String(get(() => e.name())).includes(title));
            // Opening the menu blocks until it closes, so choose the entry directly.
            if (item) { item.actions.byName('AXPress').perform(); return 'ok'; }
          }
        }
      } else {
        const matches = all(process).filter(e => label(e).some(t => t.includes(title)) &&
          (action === 'press' ? /Button|CheckBox/ : /TextField/).test(get(() => e.role())));
        const match = matches.find(e => label(e).includes(title)) ?? matches[0];
        if (match && get(() => match.enabled()) !== false) {
          try {
            if (action === 'press') { match.actions.byName('AXPress').perform(); return 'ok'; }
            process.frontmost = true;
            match.focused = true;
            delay(0.3);
            events.keystroke(text);
            return 'ok';
          } catch (error) { problem = String(error); }
        }
      }
    }
    delay(0.3);
  }
  throw new Error(`${action} "${title}" in ${name}: ${problem}`);
}
