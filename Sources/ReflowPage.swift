import Foundation

/// HTML shell + JavaScript for the reflowable (e-reader style) view.
/// Highlights are stored as character offsets into the document's text, so they can only ever cover text.
enum ReflowPage {
    static func html(body: String, initJSON: String) -> String {
        let safeInit = initJSON.replacingOccurrences(of: "</", with: "<\\/")
        return template
            .replacingOccurrences(of: "%%BODY%%", with: body)
            .replacingOccurrences(of: "%%INIT%%", with: safeInit)
    }

    private static let template = #"""
    <!doctype html>
    <html><head><meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no">
    <style>
    :root { --fs: 19px; --bg: #F4F0E6; --fg: #1B2433; --rule: rgba(120,120,120,.35); --sel: rgba(255,225,77,.55); }
    html.sepia { --bg: #F1E5C8; --fg: #3B2F1E; }
    html.dark  { --bg: #14161B; --fg: #E6E1D6; }
    html { background: var(--bg); -webkit-text-size-adjust: none; }
    body { margin: 0; background: var(--bg); color: var(--fg); -webkit-touch-callout: none; }
    #page { max-width: 42em; margin: 0 auto; padding: 36px max(26px, 5vw) 220px;
            font: var(--fs)/1.5 "New York", "Iowan Old Style", Georgia, serif; overflow-wrap: break-word; }
    #page p, #page li, #page td, #page th { white-space: pre-wrap; tab-size: 2.5em; }
    #page p { margin: 0 0 .95em; }
    #page h1, #page h2, #page h3, #page h4 { line-height: 1.25; margin: 1.3em 0 .5em; }
    #page h1 { font-size: 1.55em; } #page h2 { font-size: 1.3em; } #page h3 { font-size: 1.12em; }
    #page img { max-width: 100%; height: auto; }
    #page table { border-collapse: collapse; width: 100%; margin: 1em 0; }
    #page td p, #page th p { margin: 0; }
    #page td, #page th { border: 1px solid var(--rule); padding: .35em .6em; vertical-align: top; }
    #page a { color: inherit; }
    #page ul, #page ol { padding-left: 1.6em; }
    #page li { margin-bottom: .35em; }
    ::selection { background: var(--sel); color: inherit; }
    mark.hl { color: inherit; padding: 0; border-radius: 2px; -webkit-box-decoration-break: clone; }
    mark.c-yellow { background: rgba(255,225,77,.62); } mark.c-green { background: rgba(123,224,127,.55); }
    mark.c-blue { background: rgba(124,196,255,.55); }  mark.c-pink { background: rgba(255,143,192,.55); }
    mark.c-orange { background: rgba(255,173,77,.58); }
    mark.sr { background: rgba(255,159,10,.5); color: inherit; }
    html.dark mark.c-yellow { background: rgba(255,225,77,.45); }
    </style></head>
    <body><div id="page">%%BODY%%</div>
    <script>
    window.INIT = %%INIT%%;
    const reader = (() => {
      const page = document.getElementById('page');
      const root = document.documentElement;
      let mode = 'read', color = 'yellow', fs = 19, drag = null, pinch = null, programmatic = false;
      const COLORS = { yellow: 'rgba(255,225,77,.55)', green: 'rgba(123,224,127,.5)', blue: 'rgba(124,196,255,.5)', pink: 'rgba(255,143,192,.5)', orange: 'rgba(255,173,77,.55)' };
      const post = m => { try { window.webkit.messageHandlers.reader.postMessage(m); } catch (e) {} };

      function textNodes() {
        const w = document.createTreeWalker(page, NodeFilter.SHOW_TEXT);
        const out = []; while (w.nextNode()) out.push(w.currentNode); return out;
      }
      function offsetOf(node, off) {
        let pos = 0;
        for (const n of textNodes()) { if (n === node) return pos + off; pos += n.nodeValue.length; }
        return -1;
      }
      function locate(offset) {
        let pos = 0;
        for (const n of textNodes()) { const l = n.nodeValue.length; if (offset <= pos + l) return [n, offset - pos]; pos += l; }
        return null;
      }
      function wrap(n, a, b, h) {
        let t = n;
        if (a > 0) t = t.splitText(a);
        if (b - a < t.nodeValue.length) t.splitText(b - a);
        const m = document.createElement('mark');
        m.className = 'hl c-' + h.color; m.dataset.id = h.id;
        t.parentNode.insertBefore(m, t); m.appendChild(t);
      }
      function apply(h) {
        let pos = 0;
        for (const n of textNodes()) {
          const len = n.nodeValue.length;
          const s = Math.max(h.start, pos), e = Math.min(h.end, pos + len);
          if (s < e && n.nodeValue.trim().length) wrap(n, s - pos, e - pos, h);
          pos += len; if (pos >= h.end) break;
        }
      }
      function unwrap(id) {
        document.querySelectorAll('mark.hl[data-id="' + id + '"]').forEach(m => {
          const p = m.parentNode; while (m.firstChild) p.insertBefore(m.firstChild, m); p.removeChild(m);
        });
        page.normalize();
      }
      function caret(x, y) {
        const r = document.caretRangeFromPoint(x, y);
        if (!r || r.startContainer.nodeType !== 3 || !page.contains(r.startContainer)) return null;
        return { node: r.startContainer, off: r.startOffset };
      }
      function setSel(a, b) {
        programmatic = true;
        window.getSelection().setBaseAndExtent(a.node, a.off, b.node, b.off);
        programmatic = false;
      }
      function wordAt(c) {
        const t = c.node.nodeValue, isW = ch => /[\p{L}\p{N}'’\-]/u.test(ch);
        let s = c.off, e = c.off;
        while (s > 0 && isW(t[s - 1])) s--; while (e < t.length && isW(t[e])) e++;
        return e > s ? [{ node: c.node, off: s }, { node: c.node, off: e }] : null;
      }
      function commit(a, b) {
        const r = document.createRange();
        r.setStart(a.node, a.off); r.setEnd(b.node, b.off);
        if (r.collapsed) { r.setStart(b.node, b.off); r.setEnd(a.node, a.off); }
        if (r.collapsed) return;
        const start = offsetOf(r.startContainer, r.startOffset), end = offsetOf(r.endContainer, r.endOffset);
        const text = r.toString().replace(/\s+/g, ' ').trim();
        if (start < 0 || end <= start || !text) return;
        const h = { id: Math.random().toString(36).slice(2, 10), start, end, color, text };
        apply(h); post({ t: 'add', h });
      }
      function eraseAt(x, y) {
        const el = document.elementFromPoint(x, y);
        const m = el && el.closest && el.closest('mark.hl');
        if (m) { const id = m.dataset.id; unwrap(id); post({ t: 'remove', id }); }
      }
      const dist = e => Math.hypot(e.touches[0].clientX - e.touches[1].clientX, e.touches[0].clientY - e.touches[1].clientY);
      function ratio() { return window.scrollY / Math.max(1, document.documentElement.scrollHeight - window.innerHeight); }
      function setFont(px, silent) {
        const r = ratio(); fs = Math.min(46, Math.max(13, px)); root.style.setProperty('--fs', fs + 'px');
        window.scrollTo(0, r * Math.max(0, document.documentElement.scrollHeight - window.innerHeight));
        if (!silent) post({ t: 'font', v: fs });
      }

      document.addEventListener('selectstart', e => { if (mode !== 'read' && !programmatic) e.preventDefault(); });
      document.addEventListener('touchstart', e => {
        if (e.touches.length === 2) { drag = null; return; }
        if (e.touches.length > 2) { drag = null; return; }
        if (mode === 'read') return;
        const t = e.touches[0];
        if ((t.radiusX || 0) > 40) { drag = null; return; }
        drag = { x: t.clientX, y: t.clientY, start: caret(t.clientX, t.clientY), moved: false };
      }, { passive: true });
      document.addEventListener('touchmove', e => {
        if (pinch && e.touches.length === 2) { setFont(pinch.fs * dist(e) / pinch.d, true); return; }
        if (!drag || e.touches.length !== 1) return;
        e.preventDefault();
        const t = e.touches[0];
        if (Math.hypot(t.clientX - drag.x, t.clientY - drag.y) > 5) drag.moved = true;
        if (!drag.moved) return;
        if (mode === 'highlight') {
          const c = caret(t.clientX, t.clientY);
          if (c && drag.start) { drag.end = c; setSel(drag.start, c); }
        } else if (mode === 'erase') { eraseAt(t.clientX, t.clientY); }
      }, { passive: false });
      function finish(e) {
        if (pinch) { if (e.touches.length < 2) { post({ t: 'font', v: fs }); pinch = null; } return; }
        if (!drag) return;
        const d = drag; drag = null;
        const t = e.changedTouches[0];
        if (mode === 'highlight') {
          if (d.moved && d.start && d.end) commit(d.start, d.end);
          else if (!d.moved) { const c = caret(t.clientX, t.clientY); const w = c && wordAt(c); if (w) commit(w[0], w[1]); else post({ t: 'hint', v: 'No text there.' }); }
        } else if (mode === 'erase') { eraseAt(t.clientX, t.clientY); }
        window.getSelection().removeAllRanges();
      }
      document.addEventListener('touchend', finish, { passive: true });
      document.addEventListener('click', e => { if (e.target.closest && e.target.closest('a')) e.preventDefault(); }, true);
      document.addEventListener('touchcancel', () => { drag = null; pinch = null; window.getSelection().removeAllRanges(); }, { passive: true });

      let scrollTimer = null;
      window.addEventListener('scroll', () => {
        clearTimeout(scrollTimer);
        scrollTimer = setTimeout(() => post({ t: 'scroll', v: ratio() }), 250);
      }, { passive: true });

      return {
        setMode(m) { mode = m; window.getSelection().removeAllRanges(); },
        setColor(c) { color = c; root.style.setProperty('--sel', COLORS[c] || COLORS.yellow); },
        setFont(px) { setFont(px, false); },
        getFont() { return fs; },
        setTheme(t) { root.classList.remove('sepia', 'dark'); if (t !== 'paper') root.classList.add(t); },
        remove(id) { unwrap(id); },
        add(h) { apply(h); },
        jump(id) {
          const m = document.querySelector('mark.hl[data-id="' + id + '"]');
          if (m) m.scrollIntoView({ block: 'center', behavior: 'smooth' });
        },
        restore(r) { window.scrollTo(0, r * Math.max(0, document.documentElement.scrollHeight - window.innerHeight)); },
        headings() {
          return JSON.stringify(Array.from(page.querySelectorAll('h1,h2,h3,h4,h5,h6')).map((h, i) => {
            h.dataset.hi = i; return { i, level: +h.tagName[1], text: h.textContent.replace(/\s+/g, ' ').trim() };
          }).filter(h => h.text));
        },
        jumpHeading(i) { const h = page.querySelector('[data-hi="' + i + '"]'); if (h) h.scrollIntoView({ block: 'start', behavior: 'smooth' }); },
        search(q) {
          document.querySelectorAll('mark.sr').forEach(m => { const p = m.parentNode; while (m.firstChild) p.insertBefore(m.firstChild, m); p.removeChild(m); });
          page.normalize();
          const out = [];
          if (!q || q.length < 2) return JSON.stringify(out);
          const nodes = textNodes(); let full = ''; for (const n of nodes) full += n.nodeValue;
          const lower = full.toLowerCase(), needle = q.toLowerCase();
          let i = 0;
          while ((i = lower.indexOf(needle, i)) !== -1 && out.length < 400) {
            const s = Math.max(0, i - 50), e = Math.min(full.length, i + needle.length + 70);
            out.push({ start: i, end: i + needle.length, snippet: full.slice(s, e).replace(/\s+/g, ' ').trim() });
            i += needle.length;
          }
          return JSON.stringify(out);
        },
        show(start, end) {
          const a = locate(start), b = locate(end);
          if (!a || !b) return;
          const el = a[0].parentElement; if (el) el.scrollIntoView({ block: 'center', behavior: 'smooth' });
          programmatic = true;
          window.getSelection().setBaseAndExtent(a[0], a[1], b[0], b[1]);
          programmatic = false;
        },
        clearSelection() { window.getSelection().removeAllRanges(); }
      };
    })();
    (() => {
      const i = window.INIT;
      reader.setTheme(i.theme); reader.setColor(i.color); reader.setFont(i.font);
      i.highlights.forEach(h => reader.add(h));
      window.addEventListener('load', () => { reader.restore(i.scroll); window.webkit.messageHandlers.reader.postMessage({ t: 'ready' }); });
    })();
    </script></body></html>
    """#
}
