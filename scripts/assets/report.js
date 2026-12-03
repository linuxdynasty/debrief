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
function activeReportView() {
  const activeTab = document.querySelector('.mode-tab[aria-selected="true"]');
  return activeTab ? (activeTab.getAttribute('data-view') || 'current') : 'current';
}
function activeScrollTargets() {
  if (activeReportView() === 'history') {
    return Array.prototype.slice.call(document.querySelectorAll('#panel-history .history-section[id]'));
  }
  return groupDetails();
}
function setActiveView(view) {
  const mode = view === 'history' ? 'history' : 'current';
  const tabs = Array.prototype.slice.call(document.querySelectorAll('.mode-tab[data-view]'));
  if (!tabs.length) return;
  tabs.forEach(tab => {
    const isSel = tab.getAttribute('data-view') === mode;
    tab.classList.toggle('is-active', isSel);
    tab.setAttribute('aria-selected', isSel ? 'true' : 'false');
    tab.setAttribute('tabindex', isSel ? '0' : '-1');
  });
  const panels = Array.prototype.slice.call(document.querySelectorAll('[data-view-panel]'));
  panels.forEach(el => {
    const want = el.getAttribute('data-view-panel') === mode;
    if (want) { el.removeAttribute('hidden'); }
    else { el.setAttribute('hidden', ''); }
  });
  const targets = activeScrollTargets();
  if (targets.length) { setCurrentGroup(targets[0].id); }
}
function initViewSwitcher() {
  const list = document.querySelector('.mode-switcher[role="tablist"]');
  if (!list) return;
  const tabs = Array.prototype.slice.call(list.querySelectorAll('.mode-tab[role="tab"]'));
  if (!tabs.length) return;
  tabs.forEach(tab => {
    tab.addEventListener('click', () => {
      setActiveView(tab.getAttribute('data-view') || 'current');
    });
  });
  list.addEventListener('keydown', event => {
    const idx = tabs.indexOf(document.activeElement);
    if (idx === -1) return;
    let next = -1;
    if (event.key === 'ArrowRight') { next = (idx + 1) % tabs.length; }
    else if (event.key === 'ArrowLeft') { next = (idx - 1 + tabs.length) % tabs.length; }
    else if (event.key === 'Home') { next = 0; }
    else if (event.key === 'End') { next = tabs.length - 1; }
    if (next !== -1) {
      event.preventDefault();
      const targetTab = tabs[next];
      targetTab.focus();
      setActiveView(targetTab.getAttribute('data-view') || 'current');
    }
  });
}
function revealById(id) {
  if (!id) return;
  const target = document.getElementById(id);
  if (!target) return;
  const viewHost = target.closest('[data-view-panel]');
  if (viewHost) {
    setActiveView(viewHost.getAttribute('data-view-panel') || 'current');
  }
  let node = target;
  while (node) {
    if (node.tagName === 'DETAILS') { node.open = true; }
    node = node.parentElement;
  }
  const group = target.closest('details.group') || target.closest('.history-section');
  if (group && group.id) { setCurrentGroup(group.id); }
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
    const targets = activeScrollTargets();
    if (!targets.length) return;
    const nav = document.querySelector('.site-nav');
    const readingLine = (nav ? nav.getBoundingClientRect().height : 0) + 32;
    let current = targets[0];
    targets.forEach(g => {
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
function initReviewRepoFilter() {
  const card = document.getElementById('section-review-escapes');
  const scriptEl = document.getElementById('debrief-review-slices');
  if (!card || !scriptEl) return;
  let slices = null;
  try { slices = JSON.parse(scriptEl.textContent || '{}'); } catch (e) { return; }
  if (!slices || typeof slices !== 'object') return;
  const pills = Array.prototype.slice.call(card.querySelectorAll('.repo-pill[data-repo-filter]'));
  if (!pills.length) return;

  const kpisEl = card.querySelector('[data-review-kpis]');
  const catsEl = card.querySelector('[data-review-cats]');
  const skillsEl = card.querySelector('[data-review-skills]');
  const footEl = card.querySelector('[data-review-foot]');
  const footMainEl = footEl ? footEl.querySelector('[data-review-foot-main]') : null;
  const footCovEl = footEl ? footEl.querySelector('[data-review-foot-cov]') : null;
  const footCovText = footCovEl ? footCovEl.textContent : '';

  const mkEl = (tag, cls, txt) => {
    const el = document.createElement(tag);
    if (cls) { el.className = cls; }
    if (txt !== undefined && txt !== null) { el.textContent = String(txt); }
    return el;
  };

  const renderSlice = key => {
    const sl = slices[key];
    if (!sl) return;
    if (kpisEl) {
      kpisEl.textContent = '';
      const bugsVal = sl.real_p0 > 0
        ? (sl.real_p0 + ' P0 / ' + sl.real_p1 + ' P1 / ' + sl.real_p2 + ' P2')
        : (sl.real_p1 + ' P1 / ' + sl.real_p2 + ' P2');
      const tiles = [
        [sl.escape_rate_str || 'n/a', 'PRs With Missed Bugs (' + sl.prs_with_real_escapes + '/' + sl.prs_reviewed + ')'],
        [bugsVal, 'Bugs Caught After Push'],
        [String(sl.timing_noise_p1), 'CI-Timing False Alarms'],
        [sl.repeat_p1_rate_str || 'n/a', 'Repeat-Blocker Rate (' + sl.prs_with_repeat_p1 + '/' + sl.prs_multi_round + ' multi-round)'],
        [sl.unanswered_str || 'n/a', 'Unanswered Comments (' + sl.threads_unanswered + '/' + sl.threads_total + '; ' + sl.threads_unresolved_on_merged + ' open at merge)'],
      ];
      tiles.forEach(pair => {
        const st = mkEl('div', 'stat');
        st.appendChild(mkEl('div', 'stat-value', pair[0]));
        st.appendChild(mkEl('div', 'stat-label', pair[1]));
        kpisEl.appendChild(st);
      });
    }
    if (catsEl) {
      catsEl.textContent = '';
      const cats = Array.isArray(sl.by_category) ? sl.by_category : [];
      if (cats.length) {
        const hasP0 = cats.some(r => (r.p0 || 0) > 0);
        const wrap = mkEl('div', 'table-scroll');
        const tbl = document.createElement('table');
        const thead = document.createElement('thead');
        const htr = document.createElement('tr');
        htr.appendChild(mkEl('th', '', 'Missed Bug Category'));
        if (hasP0) { htr.appendChild(mkEl('th', 'num', 'Critical (P0)')); }
        htr.appendChild(mkEl('th', 'num', 'Blocker (P1)'));
        htr.appendChild(mkEl('th', 'num', 'Minor (P2)'));
        htr.appendChild(mkEl('th', 'num', 'Repeats'));
        htr.appendChild(mkEl('th', '', 'PRs'));
        htr.appendChild(mkEl('th', '', 'Suggested Skill / Hook Fix'));
        thead.appendChild(htr);
        tbl.appendChild(thead);
        const tbody = document.createElement('tbody');
        cats.forEach(row => {
          const tr = document.createElement('tr');
          const ctd = document.createElement('td');
          ctd.appendChild(mkEl('code', '', row.category || ''));
          tr.appendChild(ctd);
          if (hasP0) { tr.appendChild(mkEl('td', 'num', row.p0 || 0)); }
          tr.appendChild(mkEl('td', 'num', row.p1 || 0));
          tr.appendChild(mkEl('td', 'num', row.p2 || 0));
          tr.appendChild(mkEl('td', 'num', row.repeat || 0));
          const ptd = mkEl('td', 'pr-badges-cell');
          const refs = Array.isArray(row.pr_refs) ? row.pr_refs : [];
          if (!refs.length) {
            ptd.textContent = '—';
          } else {
            refs.forEach(ref => ptd.appendChild(mkEl('span', 'pr-badge', ref)));
          }
          tr.appendChild(ptd);
          tr.appendChild(mkEl('td', '', row.hint || ''));
          tbody.appendChild(tr);
        });
        tbl.appendChild(tbody);
        wrap.appendChild(tbl);
        catsEl.appendChild(wrap);
      }
    }
    if (skillsEl) {
      skillsEl.textContent = '';
      const sks = Array.isArray(sl.per_skill) ? sl.per_skill : [];
      if (sks.length) {
        const hasP0 = sks.some(r => (r.real_p0 || 0) > 0);
        skillsEl.appendChild(mkEl('div', 'review-subhead', 'Loaded Skills in Escaped PR Sessions (' + sl.joined_prs + ' PRs joined to local sessions)'));
        const wrap = mkEl('div', 'table-scroll');
        const tbl = document.createElement('table');
        const thead = document.createElement('thead');
        const htr = document.createElement('tr');
        htr.appendChild(mkEl('th', '', 'Skill Loaded'));
        htr.appendChild(mkEl('th', 'num', 'Joined PRs'));
        if (hasP0) { htr.appendChild(mkEl('th', 'num', 'Escaped P0')); }
        htr.appendChild(mkEl('th', 'num', 'Escaped P1'));
        htr.appendChild(mkEl('th', 'num', 'Escaped P2'));
        htr.appendChild(mkEl('th', '', 'Top Escaped Classes'));
        thead.appendChild(htr);
        tbl.appendChild(thead);
        const tbody = document.createElement('tbody');
        sks.forEach(row => {
          const tr = document.createElement('tr');
          const std = document.createElement('td');
          std.appendChild(mkEl('code', '', row.skill || ''));
          tr.appendChild(std);
          tr.appendChild(mkEl('td', 'num', row.prs || 0));
          if (hasP0) { tr.appendChild(mkEl('td', 'num', row.real_p0 || 0)); }
          tr.appendChild(mkEl('td', 'num', row.real_p1 || 0));
          tr.appendChild(mkEl('td', 'num', row.real_p2 || 0));
          tr.appendChild(mkEl('td', '', row.top_categories || '—'));
          tbody.appendChild(tr);
        });
        tbl.appendChild(tbody);
        wrap.appendChild(tbl);
        skillsEl.appendChild(wrap);
      }
    }
    if (footEl) {
      const srcObj = (sl.by_reviewer_source && typeof sl.by_reviewer_source === 'object') ? sl.by_reviewer_source : {};
      const srcChips = Object.entries(srcObj)
        .sort((a, b) => (b[1] - a[1]) || a[0].localeCompare(b[0]))
        .map(kv => kv[0] + ': ' + kv[1])
        .join(', ');
      const mainText = 'Reviewers observed: ' + (srcChips || 'none') +
        ' \u00b7 Joined to local sessions: ' + (sl.joined_prs || 0) + '/' + (sl.prs_reviewed || 0) +
        ' PRs (by branch or commit SHA). ' +
        'CI-pending / offline-sandbox P1s are separated from real escaped defects so skill fixes target real misses.';
      if (footMainEl) {
        footMainEl.textContent = mainText;
      } else {
        footEl.textContent = mainText + footCovText;
      }
    }
  };

  pills.forEach(btn => {
    btn.addEventListener('click', () => {
      const target = btn.getAttribute('data-repo-filter') || '__all__';
      if (!slices[target]) return;
      pills.forEach(p => {
        const active = p === btn;
        p.classList.toggle('is-active', active);
        p.setAttribute('aria-pressed', active ? 'true' : 'false');
      });
      renderSlice(target);
    });
  });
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
  initViewSwitcher();
  syncExpandLabel();
  watchGroups();
  watchNoteTooltips();
  initReviewRepoFilter();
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
