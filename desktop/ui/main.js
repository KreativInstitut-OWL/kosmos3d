const ICONS = {
  layers: '<path d="M12 3 3 8l9 5 9-5zM3 12.5l9 5 9-5M3 17l9 5 9-5"/>',
  camera: '<path d="M4 7h3l2-3h6l2 3h3a1 1 0 0 1 1 1v11a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1V8a1 1 0 0 1 1-1z"/><circle cx="12" cy="13" r="4"/>',
  cube: '<path d="m12 2 9 5v10l-9 5-9-5V7zM3 7l9 5 9-5M12 12v10"/>',
  sliders: '<path d="M3 6h10M19 6h2M3 12h3M12 12h9M3 18h9M18 18h3"/><circle cx="16" cy="6" r="2.4"/><circle cx="9" cy="12" r="2.4"/><circle cx="15" cy="18" r="2.4"/>',
  folder: '<path d="M3 6a1 1 0 0 1 1-1h5l2 3h9a1 1 0 0 1 1 1v10a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1z"/>',
  scan: '<path d="M3 8V4h4M17 4h4v4M21 16v4h-4M7 20H3v-4"/>',
  play: '<path d="M7 4v16l13-8z"/>', stop: '<rect x="6" y="6" width="12" height="12" rx="2"/>',
  check: '<path d="m4 12.5 5 5L20 6.5"/>', plus: '<path d="M12 5v14M5 12h14"/>', next: '<path d="m9 5 7 7-7 7"/>',
  search: '<circle cx="11" cy="11" r="7"/><path d="m16.5 16.5 4.5 4.5"/>', down: '<path d="M12 3v13M6 11l6 6 6-6M4 21h16"/>',
  pen: '<path d="m4 20 1-5L16 4l4 4L9 19z"/>', alert: '<path d="M12 3 2 20h20zM12 10v4M12 17v.01"/>',
  info: '<circle cx="12" cy="12" r="9"/><path d="M12 11v5M12 8v.01"/>', globe: '<circle cx="12" cy="12" r="9"/><path d="M3 12h18M12 3c3 3 3 15 0 18M12 3c-3 3-3 15 0 18"/>',
  sun: '<circle cx="12" cy="12" r="4"/><path d="M12 2v2M12 20v2M2 12h2M20 12h2M5 5l1.4 1.4M17.6 17.6 19 19M5 19l1.4-1.4M17.6 6.4 19 5"/>',
  person: '<circle cx="12" cy="8" r="4"/><path d="M4 21c0-5 4-7 8-7s8 2 8 7"/>',
};
const icon = n => `<svg viewBox="0 0 24 24" aria-hidden="true">${ICONS[n]}</svg>`;
const esc = s => String(s ?? '').replace(/[&<>"']/g, c => `&#${c.charCodeAt(0)};`);
const t = (...a) => esc(tr(...a));          // translated and safe
const $ = s => document.querySelector(s);
const STEP = { copy: 'Copying the cameras', frames: 'Pictures from the videos', masks: 'Cutting out people',
  cameras: 'Camera positions', check: 'Checking the positions', training: 'Training the splat' };

let api, settings = {}, state = { cams: [] }, projects = [], sources = [];
let tab = 'projects', off = new Set(), skipped = new Set(), copyFirst = true, more = false, drawn = '';

const big = n => Number(n).toLocaleString(german ? 'de-DE' : 'en-US');
const cams = () => state.cams.filter(c => !skipped.has(c.id));
const banner = (kind, name, body) => `<div class="info ${kind}">${icon(name)}<div class="grow">${body}</div></div>`;
const bar = v => `<div class="bar"><i style="width:${(100 * Math.min(1, v || 0)).toFixed(1)}%"></i></div>`;
const note = () => state.note ? banner(state.note.kind, state.note.kind === 'error' ? 'alert' : 'info', t(state.note.text)) : '';
const segment = (name, options, value) => `<div class="seg" role="group">${options.map(([v, label]) =>
  `<button data-do="set" data-key="${name}" data-value="${v}" class="${String(v) === String(value) ? 'on' : ''}" aria-pressed="${String(v) === String(value)}">${t(label)}</button>`).join('')}</div>`;
const button = (action, label, name, cls = '', extra = '') => `<button class="btn ${cls}" data-do="${action}" ${extra}>${name ? icon(name) : ''}${t(label)}</button>`;
const stopButton = () => button('stop', state.cancelling ? 'Stopping…' : 'Stop', 'stop', 'line', state.cancelling ? 'disabled' : '');

const pages = {
  projects() {
    const live = state.task === 'process' && state.run;
    return `<h1>${tr('Your capture<br>studio.')}</h1><p class="lead">${t('One rig. Every perspective.')}</p>
      <section class="hero"><div class="top">${icon('scan')}<span>${t(live ? 'Running' : 'From capture to splat')}</span></div>
        <h2>${tr('Make space<br>for a new dimension.')}</h2>
        <form data-form="create"><input id="new" aria-label="${t('Project name')}" placeholder="${t('Project name')}" maxlength="60">
        <button class="btn dark">${icon('plus')}${t('New Project')}</button></form></section>
      <div class="head"><h2>${t('Projects')}</h2><span class="muted">${projects.length}</span></div>
      ${projects.length ? `<div class="grid">${projects.map(p => {
        const running = live && live.project === p.name, next = Object.keys(STEP).slice(1).find(s => !p.done.includes(s));
        const text = running ? t(STEP[live.stage]) : p.splat ? t('Splat ready') : p.done.length ? t('Continue at: {a}', tr(STEP[next])) : t('Not processed yet');
        return `<button class="card row" data-do="open" data-name="${esc(p.name)}"><span class="tile ${p.splat || running ? 'on' : ''}">${icon(p.splat ? 'cube' : 'folder')}</span>
          <span class="grow"><h3>${esc(p.name)}</h3><span class="muted">${text}</span></span>${icon('next')}</button>`;
      }).join('')}</div>` : `<p>${t('No projects yet.')}</p>`}`;
  },

  cameras() {
    const busy = !!state.task;
    return `<div class="head" style="margin-top:0"><h1>${t('Cameras')}</h1>${state.task === 'copy' ? stopButton()
      : button('search', state.task === 'search' ? 'Searching…' : 'Find cameras', 'search', state.cams.length ? 'line' : '', busy ? 'disabled' : '')}</div>${note()}
      <div class="split"><div>
      ${state.cams.length ? '' : banner('', 'info', t('Switch the GoPros on and close the KOSMOS app on the phone. First time only: on each camera open Preferences > Wireless Connections > Connect Device.'))}
      ${state.cams.some(c => c.id.startsWith('insta-')) ? '' : banner('', 'globe', t('Insta360: plug it in by USB or put its card into this PC, then search. Wi-Fi also works if the PC is in the Wi-Fi of the camera.'))}
      ${state.cams.length ? `<div class="grid">${state.cams.map(c => {
        const text = c.kind === 'done' || c.failed?.length ? t('{a} copied, {b} already here', c.copied, c.present) + (c.failed || []).map(f => `<br>${esc(f)}`).join('') : t(c.text || 'Ready');
        return `<div class="card"><div class="row"><span class="tile ${c.kind === 'done' || c.kind === 'busy' ? 'on' : ''}">${icon('camera')}</span>
          <div class="grow"><h3>${esc(c.name)}</h3><span class="num ${c.kind === 'error' ? 'error-text' : 'muted'}">${text}</span></div>
          <button class="icon" data-do="rename" data-id="${esc(c.id)}" data-name="${esc(c.name)}" aria-label="${t('Rename')}" ${busy ? 'disabled' : ''}>${icon('pen')}</button>
          <input type="checkbox" class="switch" data-toggle="cam" data-id="${esc(c.id)}" aria-label="${esc(c.name)}" ${skipped.has(c.id) ? '' : 'checked'} ${busy ? 'disabled' : ''}></div>
          ${c.kind ? bar(c.value) : ''}</div>`;
      }).join('')}</div>` : ''}</div><aside>${state.cams.length ? `
      <div class="card"><label class="field" style="margin-top:0"><span>${t('Copy into project')}</span>
        <input id="project" list="names" value="${esc(settings.project)}" maxlength="60" ${busy ? 'disabled' : ''}></label>
        <datalist id="names">${projects.map(p => `<option value="${esc(p.name)}">`).join('')}</datalist>
        <div class="field" style="margin-top:14px"><span>${t('Recorded')}</span>${segment('days', [[1, 'Today'], [2, '2 days'], [7, '7 days'], [0, 'All']], settings.days)}</div>
        <div class="btns">${button('copy', 'Copy to PC', 'down', 'wide', busy || !cams().length ? 'disabled' : '')}</div>
        <p style="margin-top:14px">${t('Files stay on the cameras. One camera is copied after the other.')}</p></div>` : ''}
      ${storage(busy)}</aside></div>`;
  },

  process() {
    const run = state.run;
    if (run && (state.task === 'process' || run.status !== 'running') && run.status !== 'closed') return running(run);
    const a = settings.advanced, [steps, splats] = training(), names = projects.map(p => p.name);
    return `<h1>${settings.project ? esc(settings.project) : t('Everything in one click.')}</h1>
      <p class="lead">${t('Copies the cameras, cuts people out, calculates the camera positions, checks them and trains the splat in Spirula.')}</p>${note()}
      <div class="split"><div>
      <div class="card"><label class="field" style="margin-top:0"><span>${t('Project')}</span>
        <input id="project" list="names" value="${esc(settings.project)}" maxlength="60"></label>
        <datalist id="names">${names.map(n => `<option value="${esc(n)}">`).join('')}</datalist></div>
      <div class="card"><h3 style="margin-bottom:14px">${t('Recordings')}</h3>
        <div class="list">${sources.length ? sources.map(s => `<label class="row"><span class="tile ${isOn(s) ? 'on' : ''}">${icon(s.kind === 'insta' ? 'globe' : 'camera')}</span>
          <span class="grow"><h3>${esc(s.name)}</h3><span class="muted">${s.kind === 'insta' ? t('360° video') : t(s.media === 'photo' ? '{a} photos' : s.count === 1 ? '1 videos' : '{a} videos', s.count)} · ${esc(s.path)}</span></span>
          <input type="checkbox" class="switch" data-toggle="source" data-path="${esc(s.path)}" ${isOn(s) ? 'checked' : ''}></label>`).join('')
        : `<p>${t('No recordings in this project yet. Copy the GoPros or add the Insta360 file (.insv).')}</p>`}</div>
        <div class="btns">${button('insta', 'Add Insta360 file', 'plus', 'line')}${button('folder', 'Add folder', 'plus', 'line')}</div></div>
      <div class="card"><label class="row"><span class="tile ${cams().length && copyFirst ? 'on' : ''}">${icon('down')}</span><span class="grow">
        <h3>${cams().length ? `${t('Copy new files from the cameras first')} (${cams().length})` : t('Copy new files from the cameras first')}</h3>
        ${cams().length ? '' : `<span class="muted">${t('Find the cameras first (Cameras tab).')}</span>`}</span>
        <input type="checkbox" class="switch" data-toggle="copy" ${cams().length && copyFirst ? 'checked' : ''} ${cams().length ? '' : 'disabled'}></label></div>
      <div class="card"><button class="row plain" data-do="more" aria-expanded="${more}"><span class="tile ${changed() ? 'on' : ''}">${icon('sliders')}</span>
        <span class="grow"><h3>${t('Advanced')}</h3><span class="muted">${t(changed() ? 'You changed some values' : 'Not needed. The defaults worked well for earlier scans.')}</span></span><span class="${more ? 'turn' : ''}">${icon('next')}</span></button>
        ${more ? `<div class="fields">
          ${number('fps', 'Pictures per second from videos', 'More pictures close gaps on fast walks, but everything takes longer.', a.fps, 2)}
          <label class="row wide"><span class="grow"><h3>${t('Cut people out')}</h3><span class="muted">${t('Only switch off when nobody can be seen.')}</span></span><input type="checkbox" class="switch" data-toggle="people" ${a.people ? 'checked' : ''}></label>
          <div class="field wide"><span>${t('Accuracy of the camera positions')}</span>${segment('sfm', [['low', 'Low'], ['medium', 'Medium'], ['high', 'High'], ['extreme', 'Extreme']], a.sfm)}</div>
          ${number('steps', 'Training steps', 'More steps look better, but take longer.', a.steps || '', settings.presets[settings.quality][0])}
          ${number('splats', 'Max splats', 'More splats show finer detail. 20 million need almost all memory of a 12 GB graphics card.', a.splats || '', settings.presets[settings.quality][1])}
          ${number('resolution', 'Longest image side in pixels', 'Empty: original size.', a.resolution || '', t('Original'))}
          <div class="field"><span>${t('Colour detail (SH)')}</span>${segment('sh', [[0, '0'], [1, '1'], [2, '2'], [3, '3']], a.sh)}<p>${t('3 shows reflections best, 0 makes small files.')}</p></div>
        </div>${changed() ? `<div class="btns">${button('advanced-reset', 'Back to the defaults', '', 'line')}</div>` : ''}` : ''}</div>
      </div><aside><div class="card"><h3 style="margin-bottom:12px">${t('Quality')}</h3>
        ${segment('quality', [['quick', 'Quick'], ['good', 'Good'], ['best', 'Best']], settings.quality)}
        <p style="margin:12px 0 18px">${t('{a} steps, up to {b} million splats', big(steps), splats / 1e6)}.${steps === 40000 && splats === 2e7 ? ' ' + t('Took 21 to 22 hours for earlier scans on the RTX 4070.') : ''}</p>
        <label class="row"><span class="grow"><h3>${t('Train automatically')}</h3><span class="muted">${t('Off: everything is prepared and opened in Spirula, you press Start Training there.')}</span></span>
        <input type="checkbox" class="switch" data-toggle="train" ${settings.train ? 'checked' : ''}></label></div>
      ${storage(!!state.task)}
      <button class="btn wide" style="margin-top:14px" title="${t('Ctrl')}+Enter" data-do="process" ${state.task || !(sources.some(isOn) || (copyFirst && cams().length)) ? 'disabled' : ''}>${icon('play')}${t('Process everything')}</button></aside></div>`;
  },

  settings() {
    const tool = (name, path) => `<div class="row"><div class="grow"><h3>${t(name)}</h3><span class="${path ? 'muted' : 'error-text'}">${path ? esc(path) : t('Not found')}</span></div>${path ? `<span class="ok-text">${icon('check')}</span>` : ''}</div>`;
    return `<h1>${t('Settings')}</h1>
      <div class="head"><h2 class="ok-text">${t('Projects')}</h2></div>
      ${storage(!!state.task)}
      <div class="head"><h2 class="ok-text">${t('Appearance')}</h2></div>
      <div class="card list"><div class="row">${icon('sun')}<h3 class="grow">${t('Theme')}</h3><div style="width:240px">${segment('theme', [['dark', 'Dark'], ['light', 'Light']], settings.theme)}</div></div>
        <div class="row">${icon('globe')}<h3 class="grow">${t('Language')}</h3><div style="width:240px">${segment('language', [['en', 'English'], ['de', 'Deutsch']], german ? 'de' : 'en')}</div></div></div>
      <div class="head"><h2 class="ok-text">${t('Processing')}</h2></div>
      <div class="card list">${tool('Spirula Studio', settings.spirula)}${tool('SAM 3 model', settings.sam)}</div>
      <div class="card"><div class="row">${icon('person')}<div class="grow"><h3>${t('What is cut out of the pictures')}</h3><span class="muted">${t('English terms, separated by semicolons')}</span></div></div>
        <label class="field"><textarea id="prompt" aria-label="${t('What is cut out of the pictures')}">${esc(settings.prompt)}</textarea></label>
        <div class="btns">${button('prompt', 'Save', '', 'line')}${button('prompt-reset', 'Reset', '', 'line')}</div></div>`;
  },
};
/** Where everything is saved, on the pages that write files. */
const storage = busy => `<div class="card row" style="margin-top:14px">${icon('folder')}<div class="grow"><h3>${t('Save to')}</h3><span class="muted">${esc(settings.folder)}</span></div>
  ${button('root', 'Change', '', 'line', busy ? 'disabled' : '')}</div>`;
const changed = () => JSON.stringify(settings.advanced) !== JSON.stringify(settings.default_advanced);
const training = () => settings.presets[settings.quality].map((v, i) => [settings.advanced.steps, settings.advanced.splats][i] || v);
const number = (name, label, help, value, empty) => `<label class="field"><span>${t(label)}</span><input id="adv-${name}" data-adv="${name}" inputmode="decimal" value="${value}" placeholder="${empty}"><p>${t(help)}</p></label>`;
const setAdvanced = async changes => apply(await api.save({ advanced: { ...settings.advanced, ...changes } }));
const isOn = s => off.has(s.path) ? false : s.on || off.has('+' + s.path);

function running(run) {
  const at = run.stages.indexOf(run.stage), r = run.report, done = run.status === 'done';
  const [steps, splats] = training();
  const list = run.stages.map((s, i) => {
    const kind = done || i < at || (run.status === 'decide' && s === 'check') ? 'done' : i === at && run.status !== 'decide' ? 'now' : 'todo';
    return `<div class="step ${kind}"><span class="dot">${kind === 'done' ? icon('check') : i + 1}</span><div class="grow"><h3 style="line-height:32px">${t(STEP[s])}</h3>
      ${kind === 'now' ? `<span class="muted num">${t(run.text)}&nbsp;</span>${bar(run.value)}` : ''}</div></div>`;
  }).join('');
  const rows = r?.folders ? Object.values(r.folders) : [];
  return `<div class="head" style="margin-top:0"><h1>${done ? t(run.stages.includes('training') ? 'Your splat is ready.' : 'Finished.') : esc(run.project)}</h1>${run.status === 'running' ? stopButton() : ''}</div>
    ${run.status === 'decide' ? banner('error', 'alert', `<h3>${t('This result looks wrong')}</h3>${r.problems.map(p => t(p)).join('<br>')}<br><br>${t('Training would take many hours and probably show double walls. Better: record again or leave out a camera.')}`) : note()}
    ${done && !run.stages.includes('training') ? banner('', 'info', t('The dataset is ready. In Spirula set Training steps to {a} and Max splats to {b}, then press Start Training.', steps, splats)) : ''}
    <div class="card steps">${list}</div>
    ${rows.length ? `<div class="card"><h3>${t('Pictures used')}</h3>${rows.map(f => `<div style="margin-top:16px"><div class="row"><span class="grow">${esc(f.label)}</span>
      <span class="muted num">${t('{a} of {b}', f.used, f.total)}</span></div>${bar(f.used / Math.max(1, f.total))}</div>`).join('')}
      ${r.removed ? `<p style="margin-top:16px">${t('{a} pictures in the wrong place were left out. The files are still there.', r.removed)}</p>` : ''}
      ${(r.warnings || []).map(w => `<p class="warn-text" style="margin-top:8px">${t(w)}</p>`).join('')}</div>` : ''}
    ${run.status === 'running' ? `<p style="margin-top:18px">${t('Keep the PC on. Windows Update can restart it; then just press Process everything again.')}</p>` : `<div class="btns">
      ${done && run.stages.includes('training') ? button('splat', 'Show splat', 'cube') : ''}
      ${run.status === 'stopped' ? button('again', 'Continue', 'play') : ''}
      ${done || run.status === 'decide' ? button('spirula', 'Open in Spirula', 'play', 'line') : ''}
      ${run.status === 'decide' ? button('anyway', 'Train anyway', 'alert', 'line') : ''}
      ${button('close', 'Back', '', 'line')}</div>`}`;
}

/** Redraws only when something changed; typing and focus survive. */
function draw(force) {
  const html = pages[tab]();
  if (!force && html === drawn) { const a = $('#nav .activity'), now = activity(); if ((a?.outerHTML || '') !== now) drawNav(); return; }
  const el = document.activeElement, typing = el?.id && 'value' in el ? { id: el.id, value: el.value, at: el.selectionStart } : null;
  // The same control gets the focus back, for keyboard use.
  const mark = el?.dataset?.do || el?.dataset?.toggle ? Object.entries(el.dataset).map(([k, v]) => `[data-${k}="${CSS.escape(v)}"]`).join('') : '';
  drawn = html;
  $('#page').innerHTML = html;
  const again = typing ? document.getElementById(typing.id) : mark ? $('#page ' + mark) : null;
  if (again) {
    again.focus({ preventScroll: true });
    if (typing) { again.value = typing.value; again.setSelectionRange?.(typing.at, typing.at); }
  }
  drawNav();
}
function drawNav() {
  const items = [['projects', 'Projects', 'layers'], ['cameras', 'Cameras', 'camera'], ['process', 'Process', 'cube'], ['settings', 'Settings', 'sliders']];
  $('#nav').innerHTML = `<div class="brand"><img src="logo.png" alt=""><div><b>KOSMOS 3D</b><span>KreativInstitut.OWL</span></div></div>`
    + items.map(([id, label, i], n) => `<button data-do="tab" data-tab="${id}" title="${t(label)} (${t('Ctrl')}+${n + 1})" class="${id === tab ? 'on' : ''}" ${id === tab ? 'aria-current="page"' : ''}>${icon(i)}<span>${t(label)}</span></button>`).join('')
    + activity();
}
/** What runs in the background, visible from every page. */
function activity() {
  const run = state.run, copying = state.cams.filter(c => c.kind === 'busy');
  const [title, text, value, to] = state.task === 'process' && run ? [run.project, t(STEP[run.stage]), run.value, 'process']
    : state.task === 'copy' ? [tr('Copying the cameras'), esc(copying[0]?.name), copying[0]?.value, 'cameras']
    : state.task === 'search' ? [tr('Searching…'), '', null, 'cameras'] : [];
  return title ? `<button class="activity" data-do="tab" data-tab="${to}"><b>${esc(title)}</b><span>${text || ''}</span>${value == null ? '' : bar(value)}</button>` : '';
}

function apply(s) {
  settings = s;
  german = s.language ? s.language === 'de' : s.german;
  document.documentElement.lang = german ? 'de' : 'en';
  document.documentElement.dataset.theme = s.theme;
}
function toast(text) {
  $('#toast').textContent = tr(text);
  $('#toast').classList.add('on');
  setTimeout(() => $('#toast').classList.remove('on'), 2500);
}
async function reload() {
  projects = await api.projects();
  sources = await api.sources(settings.project);
}
async function go(next) { tab = next; await reload(); draw(true); scrollTo(0, 0); }
async function setProject(name) {
  if (name !== settings.project) { off.clear(); apply(await api.save({ project: name })); }
  sources = await api.sources(name);
  draw();
}
function ask(title, value) {
  const d = $('#dialog');
  d.innerHTML = `<form method="dialog"><h2>${t(title)}</h2><input id="answer" value="${esc(value)}" maxlength="40" aria-label="${t(title)}">
    <div class="btns"><button class="btn line" value="" formnovalidate type="button" onclick="this.closest('dialog').close('')">${t('Cancel')}</button><button class="btn" value="ok">${t('Save')}</button></div></form>`;
  d.returnValue = '';
  d.showModal();
  $('#answer').select();
  return new Promise(done => d.addEventListener('close', () => done(d.returnValue === 'ok' ? $('#answer').value : null), { once: true }));
}
async function start(accept = false, project = settings.project, withCams = true) {
  const list = withCams && copyFirst ? cams().map(c => c.id) : [];
  const unused = sources.filter(s => !isOn(s)).map(s => s.path);
  await api.process(project, unused, list, accept);
  await poll();
  scrollTo(0, 0);
}

const actions = {
  tab: d => go(d.tab),
  open: async d => { await setProject(d.name); if (state.run?.project !== d.name && state.task !== 'process') state.run = null, await api.close_run(); go('process'); },
  search: () => api.search(),
  stop: () => api.cancel(),
  copy: async () => { if (!settings.project) return $('#project').focus(); await api.copy(settings.project, cams().map(c => c.id)); },
  rename: async d => { const name = await ask('Name of this camera', d.name); if (name !== null) apply(await api.rename(d.id, name)); },
  more: () => { more = !more; draw(true); },
  'advanced-reset': async () => { apply(await api.save({ advanced: settings.default_advanced })); draw(true); },
  set: async d => { if (d.key === 'sfm' || d.key === 'sh') { await setAdvanced({ [d.key]: d.key === 'sh' ? Number(d.value) : d.value }); return draw(true); }
    const v = d.key === 'days' ? Number(d.value) : d.value; apply(await api.save({ [d.key]: v })); draw(true); },
  insta: async () => { sources = await api.add_insta(settings.project); draw(); },
  folder: async () => { sources = await api.add_folder(settings.project); draw(); },
  process: () => settings.project ? start() : $('#project').focus(),
  again: () => start(false, state.run.project),
  anyway: () => start(true, state.run.project, false),
  close: async () => { await api.close_run(); await reload(); },
  splat: () => api.show_splat(state.run.project),
  spirula: () => api.open_spirula(state.run.project),
  root: async () => { apply(await api.choose_root()); await reload(); draw(true); },
  prompt: async () => { apply(await api.save({ prompt: $('#prompt').value.trim() || settings.default_prompt })); toast('Saved'); draw(true); },
  'prompt-reset': async () => { document.activeElement.blur(); apply(await api.save({ prompt: settings.default_prompt })); draw(true); },
};
document.addEventListener('click', async e => {
  const b = e.target.closest('[data-do]');
  if (!b || b.disabled) return;
  await actions[b.dataset.do](b.dataset);
  await poll();
});
document.addEventListener('change', async e => {
  const el = e.target, d = el.dataset;
  if (el.id === 'project') return setProject(el.value.trim());
  if (d.adv) {
    // "20.000.000" and "0,5": separators of both languages
    const raw = el.value.replace(/\s/g, ''), plain = d.adv === 'fps' ? raw.replace(',', '.') : raw.replace(/[.,]/g, '');
    await setAdvanced({ [d.adv]: plain === '' ? settings.default_advanced[d.adv] : plain });
    el.value = settings.advanced[d.adv] || '';
  }
  if (d.toggle === 'people') await setAdvanced({ people: el.checked });
  if (d.toggle === 'cam') el.checked ? skipped.delete(d.id) : skipped.add(d.id);
  if (d.toggle === 'source') { off.delete(d.path); off.delete('+' + d.path); off.add(el.checked ? '+' + d.path : d.path); }
  if (d.toggle === 'copy') copyFirst = el.checked;
  if (d.toggle === 'train') apply(await api.save({ train: el.checked }));
  draw();
});
document.addEventListener('submit', async e => {
  if (e.target.dataset.form !== 'create') return;
  e.preventDefault();
  const name = $('#new').value.trim();
  if (!name) return $('#new').focus();
  off.clear();
  const made = await api.create_project(name);
  apply(await api.save({ project: made }));
  await api.close_run();
  go('process');
});

// The shortcuts people know from other desktop programs.
document.addEventListener('keydown', e => {
  if (!(e.ctrlKey || e.metaKey) || e.altKey || $('#dialog').open) return;
  const page = ['projects', 'cameras', 'process', 'settings'][Number(e.key) - 1];
  if (page) go(page);
  else if (e.key === 'n') go('projects').then(() => $('#new').focus());
  else if (e.key === 'Enter') $('[data-do=process]:not(:disabled)')?.click();
  else return;
  e.preventDefault();
});

async function poll() {
  const before = state.task;
  state = await api.state();
  if (before && !state.task) await reload(); // work ended: new files
  draw();
}
async function begin() {
  api = window.pywebview.api;
  apply(await api.settings());
  await reload();
  await poll();
  setInterval(poll, 500);
}
window.pywebview?.api ? begin() : window.addEventListener('pywebviewready', begin);
