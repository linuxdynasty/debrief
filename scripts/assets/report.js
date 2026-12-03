const THEME_KEY = 'debrief-theme';
const VALID_THEMES = new Set([
  'auto', 'classic', 'light', 'github-light', 'catppuccin-latte', 'solarized-light', 'gruvbox-light',
  'dark', 'tokyo-night', 'catppuccin-mocha', 'dracula', 'nord', 'one-dark', 'gruvbox-dark', 'github-dark'
]);
function applyTheme(mode) {
  const clean = VALID_THEMES.has(mode) ? mode : 'auto';
  const root = document.documentElement;
  if (clean === 'auto') {
    root.removeAttribute('data-theme');
  } else {
    root.setAttribute('data-theme', clean);
  }
  const sel = document.getElementById('theme-select');
  if (sel && sel.value !== clean) { sel.value = clean; }
  const btn = document.getElementById('theme-toggle');
  if (btn) {
    btn.textContent = clean === 'light' ? 'Light' : (clean === 'dark' ? 'Dark' : 'Auto');
    btn.setAttribute('aria-label', 'Color theme: ' + clean);
  }
}
function setTheme(mode) {
  const clean = VALID_THEMES.has(mode) ? mode : 'auto';
  try {
    if (clean === 'auto') { localStorage.removeItem(THEME_KEY); } else { localStorage.setItem(THEME_KEY, clean); }
  } catch (e) {}
  applyTheme(clean);
}
function cycleTheme() {
  let mode = 'auto';
  try { mode = localStorage.getItem(THEME_KEY) || 'auto'; } catch (e) { mode = 'auto'; }
  const next = mode === 'auto' ? 'classic' : (mode === 'classic' ? 'dark' : 'auto');
  setTheme(next);
}
function copyString(text, onDone) {
  if (!text) return;
  if (navigator.clipboard && navigator.clipboard.writeText) {
    navigator.clipboard.writeText(text).then(onDone).catch(() => {
      fallbackCopy(text, onDone);
    });
  } else {
    fallbackCopy(text, onDone);
  }
}
function fallbackCopy(text, onDone) {
  const ta = document.createElement('textarea');
  ta.value = text;
  ta.setAttribute('readonly', '');
  ta.style.position = 'fixed';
  ta.style.opacity = '0';
  document.body.appendChild(ta);
  ta.select();
  try {
    document.execCommand('copy');
    if (onDone) onDone();
  } catch (e) {}
  document.body.removeChild(ta);
}
function copyText(btn) {
  const code = btn.previousElementSibling;
  if (!code) return;
  copyString(code.textContent, () => {
    btn.textContent = 'Copied!';
    setTimeout(() => { btn.textContent = 'Copy'; }, 1800);
  });
}
function copyRuleItem(idx) {
  const cb = document.getElementById('rule-' + idx);
  if (!cb) return;
  copyString(cb.dataset.text || '', () => {
    const btn = cb.parentElement.querySelector('.copy-btn');
    if (btn) { btn.textContent = 'Copied!'; setTimeout(() => { btn.textContent = 'Copy'; }, 1800); }
  });
}
function copyAllCheckedRules() {
  const cbs = document.querySelectorAll('.cmd-checkbox:checked');
  const texts = [];
  cbs.forEach(cb => { if (cb.dataset.text) texts.push(cb.dataset.text); });
  if (!texts.length) return;
  copyString(texts.join('\n\n'), () => {
    const btn = document.querySelector('.rules-actions .copy-all-btn');
    if (btn) {
      btn.textContent = 'Copied ' + texts.length + ' items!';
      btn.classList.add('copied');
      setTimeout(() => { btn.textContent = 'Copy All Checked'; btn.classList.remove('copied'); }, 1800);
    }
  });
}
function copyAgentBrief(btn) {
  const pre = document.getElementById('agent-brief-markdown');
  if (!pre) return;
  const orig = btn ? btn.textContent : '';
  copyString(pre.textContent || '', () => {
    if (btn) {
      btn.textContent = 'Brief copied!';
      btn.classList.add('copied');
      setTimeout(() => { btn.textContent = orig; btn.classList.remove('copied'); }, 1800);
    }
  });
}
function updateHourHistogram(offsetHours) {
  const periods = [
    { label: 'Morning (6-12)', range: [6,7,8,9,10,11] },
    { label: 'Afternoon (12-18)', range: [12,13,14,15,16,17] },
    { label: 'Evening (18-24)', range: [18,19,20,21,22,23] },
    { label: 'Night (0-6)', range: [0,1,2,3,4,5] }
  ];
  const adj = {};
  for (const [hr, cnt] of Object.entries(rawUtcHours)) {
    const nh = (parseInt(hr, 10) + offsetHours + 24) % 24;
    adj[nh] = (adj[nh] || 0) + cnt;
  }
  const rows = periods.map(p => ({ label: p.label, count: p.range.reduce((s, h) => s + (adj[h] || 0), 0) }));
  const maxC = Math.max(...rows.map(r => r.count), 1);
  const el = document.getElementById('hour-histogram');
  if (!el) return;
  el.textContent = '';
  rows.forEach(r => {
    const row = document.createElement('div'); row.className = 'bar-row';
    const lbl = document.createElement('div'); lbl.className = 'bar-label'; lbl.textContent = r.label;
    const trk = document.createElement('div'); trk.className = 'bar-track';
    const fil = document.createElement('div'); fil.className = 'bar-fill';
    fil.style.width = ((r.count / maxC) * 100) + '%';
    trk.appendChild(fil);
    const val = document.createElement('div'); val.className = 'bar-value'; val.textContent = r.count;
    row.appendChild(lbl); row.appendChild(trk); row.appendChild(val);
    el.appendChild(row);
  });
}
function groupDetails() {
  return Array.prototype.slice.call(document.querySelectorAll('details.group'));
}
function syncExpandLabel() {
  const btn = document.getElementById('expand-toggle');
  if (!btn) return;
  const groups = groupDetails();
  const allOpen = groups.length > 0 && groups.every(g => g.open);
  btn.textContent = allOpen ? 'Collapse all' : 'Expand all';
  btn.setAttribute('aria-expanded', allOpen ? 'true' : 'false');
}
function toggleAllGroups() {
  const groups = groupDetails();
  const allOpen = groups.length > 0 && groups.every(g => g.open);
  groups.forEach(g => { g.open = !allOpen; });
  syncExpandLabel();
}
function revealById(id) {
  if (!id) return;
  const target = document.getElementById(id);
  if (!target) return;
  let node = target;
  while (node) {
    if (node.tagName === 'DETAILS') { node.open = true; }
    node = node.parentElement;
  }
  const group = target.closest('details.group');
  if (group) { setCurrentGroup(group.id); }
  syncExpandLabel();
  requestAnimationFrame(() => { try { target.scrollIntoView({ block: 'nearest' }); } catch (e) {} });
}
function revealHash() {
  revealById(decodeURIComponent((location.hash || '').replace('#', '')));
}
function reportNavLinks() {
  return Array.prototype.slice.call(document.querySelectorAll('.site-nav a[href^="#"]'));
}
function setCurrentGroup(id) {
  reportNavLinks().forEach(a => {
    if (a.getAttribute('href') === '#' + id) { a.setAttribute('aria-current', 'true'); }
    else { a.removeAttribute('aria-current'); }
  });
}
function watchNoteTooltips() {
  const notes = Array.prototype.slice.call(document.querySelectorAll('details.note'));
  if (!notes.length) return;
  document.documentElement.setAttribute('data-tooltips', 'true');
  const contentFor = note => Array.prototype.find.call(note.children, el => el.tagName === 'P' || el.tagName === 'UL');
  const position = note => {
    const content = contentFor(note);
    const summary = note.querySelector('summary');
    if (!content || !summary) return;
    requestAnimationFrame(() => {
      if (!note.open && !note.classList.contains('tooltip-hover')) return;
      const rect = summary.getBoundingClientRect();
      const width = Math.min(360, window.innerWidth - 40);
      content.style.width = width + 'px';
      const height = content.offsetHeight;
      const left = Math.max(20, Math.min(rect.left, window.innerWidth - width - 20));
      let top = rect.bottom + 8;
      if (top + height > window.innerHeight - 20) { top = Math.max(20, rect.top - height - 8); }
      content.style.left = Math.round(left) + 'px';
      content.style.top = Math.round(top) + 'px';
      content.style.visibility = 'visible';
    });
  };
  notes.forEach((note, index) => {
    const summary = note.querySelector('summary');
    const content = contentFor(note);
    if (summary && content) {
      if (!content.id) { content.id = 'method-note-' + (index + 1); }
      content.setAttribute('role', 'tooltip');
      summary.setAttribute('aria-describedby', content.id);
      if (!summary.getAttribute('aria-label')) { summary.setAttribute('aria-label', summary.textContent.trim() || 'How to read'); }
    }
    note.addEventListener('pointerenter', () => {
      note.classList.remove('tooltip-dismissed');
      note.classList.add('tooltip-hover');
      position(note);
    });
    note.addEventListener('pointerleave', () => {
      note.classList.remove('tooltip-hover', 'tooltip-dismissed');
    });
    if (summary) { summary.addEventListener('click', () => position(note)); }
  });
  document.addEventListener('click', event => {
    notes.forEach(note => { if (note.open && !note.contains(event.target)) { note.open = false; } });
  });
  document.addEventListener('keydown', event => {
    if (event.key !== 'Escape') return;
    notes.forEach(note => {
      note.open = false;
      note.classList.remove('tooltip-hover');
      note.classList.add('tooltip-dismissed');
    });
  });
  window.addEventListener('scroll', () => {
    notes.forEach(note => { note.open = false; note.classList.remove('tooltip-hover'); });
  }, { passive: true });
  window.addEventListener('resize', () => { notes.filter(n => n.open).forEach(position); });
}
function watchGroups() {
  const links = reportNavLinks();
  const groups = groupDetails();
  if (!groups.length) return;
  const updateFromScroll = () => {
    const nav = document.querySelector('.site-nav');
    const readingLine = (nav ? nav.getBoundingClientRect().height : 0) + 32;
    let current = groups[0];
    groups.forEach(g => {
      if (g.getBoundingClientRect().top <= readingLine) { current = g; }
    });
    setCurrentGroup(current.id);
  };
  let scheduled = false;
  const scheduleUpdate = () => {
    if (scheduled) return;
    scheduled = true;
    requestAnimationFrame(() => { scheduled = false; updateFromScroll(); });
  };
  links.forEach(a => a.addEventListener('click', () => {
    setCurrentGroup(a.getAttribute('href').slice(1));
    requestAnimationFrame(updateFromScroll);
  }));
  groups.forEach(g => {
    const summary = g.querySelector('summary');
    if (summary) {
      summary.addEventListener('click', () => {
        if (!g.open) { setCurrentGroup(g.id); }
        requestAnimationFrame(updateFromScroll);
      });
    }
  });
  window.addEventListener('scroll', scheduleUpdate, { passive: true });
  window.addEventListener('resize', scheduleUpdate);
  updateFromScroll();
}
document.addEventListener('DOMContentLoaded', () => {
  let saved = 'auto';
  try { saved = localStorage.getItem(THEME_KEY) || 'auto'; } catch (e) { saved = 'auto'; }
  applyTheme(saved);
  const themeSel = document.getElementById('theme-select');
  if (themeSel) { themeSel.addEventListener('change', () => setTheme(themeSel.value)); }
  const themeBtn = document.getElementById('theme-toggle');
  if (themeBtn) { themeBtn.addEventListener('click', cycleTheme); }
  const sel = document.getElementById('timezone-select');
  if (sel) {
    sel.addEventListener('change', () => {
      const off = parseInt(sel.value, 10);
      updateHourHistogram(Number.isNaN(off) ? 0 : off);
    });
    const initOff = parseInt(sel.value, 10);
    updateHourHistogram(Number.isNaN(initOff) ? -5 : initOff);
  }
  syncExpandLabel();
  watchGroups();
  watchNoteTooltips();
  revealHash();
  const expandBtn = document.getElementById('expand-toggle');
  if (expandBtn) { expandBtn.addEventListener('click', toggleAllGroups); }
  groupDetails().forEach(g => g.addEventListener('toggle', syncExpandLabel));
  window.addEventListener('hashchange', revealHash);
  document.addEventListener('click', event => {
    const a = event.target && event.target.closest ? event.target.closest('a.metric-link[href^="#"]') : null;
    if (a) { revealById(decodeURIComponent((a.getAttribute('href') || '').slice(1))); }
  });
  const printOpen = () => { groupDetails().forEach(g => { g.dataset.wasOpen = g.open ? '1' : '0'; g.open = true; }); };
  const printRestore = () => { groupDetails().forEach(g => { if (g.dataset.wasOpen === '0') { g.open = false; } }); };
  window.addEventListener('beforeprint', printOpen);
  window.addEventListener('afterprint', printRestore);
});
