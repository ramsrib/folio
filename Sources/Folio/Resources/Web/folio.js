(() => {
  const post = (name, body) => {
    try {
      window.webkit?.messageHandlers?.[name]?.postMessage(body);
    } catch (_) {}
  };

  let mermaidThemeKey = null;

  function isDarkActive() {
    const t = document.documentElement.getAttribute('data-theme') || 'system';
    if (t === 'dark') return true;
    if (t === 'light') return false;
    return window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches;
  }

  function mermaidConfig() {
    const theme = document.documentElement.getAttribute('data-theme') || 'system';
    const dark = isDarkActive();
    const fontFamily = getComputedStyle(document.documentElement).getPropertyValue('--ui-font') || '-apple-system, sans-serif';
    const key = `${theme}:${dark ? 'dark' : 'light'}`;

    let vars;
    if (theme === 'paper' && !dark) {
      vars = {
        background: 'transparent',
        primaryColor: '#f3ebd4',
        primaryTextColor: '#1d1d1f',
        primaryBorderColor: '#b5996a',
        secondaryColor: '#ebe0c2',
        secondaryTextColor: '#1d1d1f',
        secondaryBorderColor: '#b5996a',
        tertiaryColor: '#f7f1df',
        tertiaryTextColor: '#1d1d1f',
        lineColor: '#7a6342',
        textColor: '#1d1d1f',
        actorBkg: '#f3ebd4',
        actorBorder: '#b5996a',
        actorTextColor: '#1d1d1f',
        actorLineColor: '#9c835c',
        signalColor: '#5c492d',
        signalTextColor: '#1d1d1f',
        noteBkgColor: '#efe5c8',
        noteBorderColor: '#c2a878',
        noteTextColor: '#1d1d1f',
        edgeLabelBackground: '#faf5e6',
        fontFamily
      };
    } else if (theme === 'paper' && dark) {
      vars = {
        background: 'transparent',
        primaryColor: '#362e18',
        primaryTextColor: '#e5dfcf',
        primaryBorderColor: '#9e824d',
        secondaryColor: '#2c2512',
        secondaryTextColor: '#e5dfcf',
        secondaryBorderColor: '#8a7040',
        tertiaryColor: '#3d341b',
        tertiaryTextColor: '#e5dfcf',
        lineColor: '#b89c66',
        textColor: '#e5dfcf',
        actorBkg: '#362e18',
        actorBorder: '#9e824d',
        actorTextColor: '#e5dfcf',
        actorLineColor: '#8a7040',
        signalColor: '#d4ba84',
        signalTextColor: '#e5dfcf',
        noteBkgColor: '#3d341b',
        noteBorderColor: '#9e824d',
        noteTextColor: '#e5dfcf',
        edgeLabelBackground: '#282211',
        fontFamily
      };
    } else if (dark) {
      vars = {
        background: 'transparent',
        primaryColor: '#2a2a2e',
        primaryTextColor: '#f5f5f7',
        primaryBorderColor: '#54545c',
        secondaryColor: '#232327',
        secondaryTextColor: '#f5f5f7',
        secondaryBorderColor: '#48484f',
        tertiaryColor: '#313136',
        tertiaryTextColor: '#f5f5f7',
        lineColor: '#8e8e98',
        textColor: '#f5f5f7',
        actorBkg: '#2a2a2e',
        actorBorder: '#54545c',
        actorTextColor: '#f5f5f7',
        actorLineColor: '#63636c',
        signalColor: '#c8c8d0',
        signalTextColor: '#f5f5f7',
        noteBkgColor: '#313136',
        noteBorderColor: '#54545c',
        noteTextColor: '#f5f5f7',
        edgeLabelBackground: '#1e1e1e',
        fontFamily
      };
    } else {
      vars = {
        background: 'transparent',
        primaryColor: '#f4f5f7',
        primaryTextColor: '#1d1d1f',
        primaryBorderColor: '#c4c7ce',
        secondaryColor: '#eceef2',
        secondaryTextColor: '#1d1d1f',
        secondaryBorderColor: '#c4c7ce',
        tertiaryColor: '#f9fafb',
        tertiaryTextColor: '#1d1d1f',
        lineColor: '#6e6e73',
        textColor: '#1d1d1f',
        actorBkg: '#f4f5f7',
        actorBorder: '#c4c7ce',
        actorTextColor: '#1d1d1f',
        actorLineColor: '#9a9aa0',
        signalColor: '#3a3a3e',
        signalTextColor: '#1d1d1f',
        noteBkgColor: '#f4f5f7',
        noteBorderColor: '#c4c7ce',
        noteTextColor: '#1d1d1f',
        edgeLabelBackground: '#ffffff',
        fontFamily
      };
    }
    return { key, config: { startOnLoad: false, securityLevel: 'strict', theme: 'base', themeVariables: vars, fontFamily } };
  }

  let mermaidLoadPromise = null;
  function ensureMermaidLoaded() {
    if (typeof window.mermaid !== 'undefined') return Promise.resolve();
    if (mermaidLoadPromise) return mermaidLoadPromise;
    mermaidLoadPromise = new Promise((resolve, reject) => {
      const s = document.createElement('script');
      s.src = 'folio-asset://web/mermaid.min.js';
      s.onload = () => resolve();
      s.onerror = (err) => { mermaidLoadPromise = null; reject(err); };
      document.head.appendChild(s);
    });
    return mermaidLoadPromise;
  }

  async function renderMermaid() {
    const nodes = document.querySelectorAll('pre.mermaid');
    if (!nodes.length) return;
    try {
      await ensureMermaidLoaded();
    } catch (_) {
      return;
    }
    if (typeof window.mermaid === 'undefined') return;
    const { key, config } = mermaidConfig();
    if (mermaidThemeKey !== key) {
      window.mermaid.initialize(config);
      mermaidThemeKey = key;
    }
    for (const el of nodes) {
      const source = el.parentElement?.querySelector('.mermaid-source')?.textContent ?? el.textContent;
      const id = 'mmd-' + Math.random().toString(36).slice(2, 10);
      try {
        const { svg } = await window.mermaid.render(id, source);
        el.innerHTML = svg;
      } catch (err) {
        el.textContent = source;
      }
    }
    layoutBlocks();
  }

  // ---- Scroll-overflow fades and figure styling inside the unified reading column ----
  function updateScrollFade(outer, scroller) {
    const left = scroller.scrollLeft > 2;
    const right = (scroller.scrollWidth - scroller.clientWidth - scroller.scrollLeft) > 2;
    outer.dataset.scrollLeft = left ? '1' : '0';
    outer.dataset.scrollRight = right ? '1' : '0';
  }

  function layoutBlocks() {
    const root = document.getElementById('folio-root');
    if (!root) return;

    const scrollables = [
      ...Array.from(root.querySelectorAll('.table-outer')).map(outer => ({
        outer,
        scroller: outer.querySelector('.table-wrap')
      })),
      ...Array.from(root.querySelectorAll('.code-block')).map(outer => ({
        outer,
        scroller: outer.querySelector('pre')
      }))
    ];

    for (const { outer, scroller } of scrollables) {
      if (!scroller) continue;
      updateScrollFade(outer, scroller);
      if (!scroller.dataset.scrollFadeWired) {
        scroller.dataset.scrollFadeWired = '1';
        scroller.addEventListener('scroll', () => updateScrollFade(outer, scroller), { passive: true });
      }
    }
  }

  let resizeTimer = null;
  window.addEventListener('resize', () => {
    if (resizeTimer) clearTimeout(resizeTimer);
    resizeTimer = setTimeout(layoutBlocks, 40);
  }, { passive: true });

  function closeLightbox() {
    const lb = document.getElementById('folio-lightbox');
    if (lb) {
      lb.remove();
      post('folioLightbox', { open: false });
    }
  }

  function openLightbox(img) {
    closeLightbox();
    const overlay = document.createElement('div');
    overlay.id = 'folio-lightbox';
    overlay.setAttribute('role', 'dialog');
    overlay.setAttribute('aria-modal', 'true');

    const full = document.createElement('img');
    full.src = img.currentSrc || img.src;
    full.alt = img.alt || '';
    overlay.appendChild(full);

    const captionText = (img.alt || '').trim();
    if (captionText) {
      const cap = document.createElement('div');
      cap.className = 'folio-lightbox-caption';
      cap.textContent = captionText;
      overlay.appendChild(cap);
    }

    overlay.addEventListener('click', () => closeLightbox());
    document.body.appendChild(overlay);
    post('folioLightbox', { open: true });
  }

  window.addEventListener('keydown', (e) => {
    if (e.key === 'Escape' && document.getElementById('folio-lightbox')) {
      e.preventDefault();
      e.stopPropagation();
      closeLightbox();
    }
  }, true);

  function wireInteractiveControls() {
    document.querySelectorAll('#folio-root img').forEach((img) => {
      if (img.dataset.zoomWired || img.closest('a[href]')) return;
      img.dataset.zoomWired = '1';
      img.classList.add('folio-zoomable');
      img.addEventListener('click', (e) => {
        e.preventDefault();
        openLightbox(img);
      });
    });

    document.querySelectorAll('[data-copy]').forEach((btn) => {
      if (btn.dataset.wired) return;
      btn.dataset.wired = '1';
      btn.addEventListener('click', (e) => {
        e.preventDefault();
        const block = btn.closest('.code-block, .mermaid-block');
        const text = block?.querySelector('.mermaid-source')?.textContent
          ?? block?.querySelector('pre code')?.textContent
          ?? '';
        post('folioCopy', { text });
        const orig = btn.textContent;
        btn.textContent = 'Copied';
        setTimeout(() => { btn.textContent = orig; }, 1200);
      });
    });

    document.querySelectorAll('[data-toggle-panel]').forEach((btn) => {
      if (btn.dataset.wired) return;
      btn.dataset.wired = '1';
      btn.addEventListener('click', () => {
        const panelId = btn.getAttribute('data-toggle-panel');
        const panel = panelId ? document.getElementById(panelId) : null;
        if (!panel) return;
        const willOpen = !panel.open;
        // Close sibling metadata drawers so only one drawer opens at a time
        document.querySelectorAll('.fm-drawer').forEach((d) => {
          if (d !== panel) d.open = false;
        });
        document.querySelectorAll('[data-toggle-panel]').forEach((b) => {
          if (b !== btn) b.setAttribute('aria-expanded', 'false');
        });
        panel.open = willOpen;
        btn.setAttribute('aria-expanded', willOpen ? 'true' : 'false');
      });
    });
  }

  // ---- Find in page (searches prose, tables, code, AND frontmatter!) ----
  let findMarks = [];
  let findCurrent = 0;

  function clearFind() {
    for (const mark of findMarks) {
      const parent = mark.parentNode;
      if (!parent) continue;
      parent.replaceChild(document.createTextNode(mark.textContent || ''), mark);
      parent.normalize();
    }
    findMarks = [];
    findCurrent = 0;
  }

  function runFind(query, caseSensitive, targetIndex) {
    clearFind();
    const root = document.getElementById('folio-root');
    if (!root || !query) {
      post('folioFindResult', { total: 0, current: 0 });
      return;
    }

    const needle = caseSensitive ? query : query.toLowerCase();
    const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT, {
      acceptNode(node) {
        const parent = node.parentElement;
        if (!parent) return NodeFilter.FILTER_REJECT;
        if (parent.closest('script, style, .mermaid-source, .copy-code-btn, svg')) {
          return NodeFilter.FILTER_REJECT;
        }
        return node.nodeValue && node.nodeValue.length > 0
          ? NodeFilter.FILTER_ACCEPT
          : NodeFilter.FILTER_REJECT;
      }
    });

    const textNodes = [];
    let n;
    while ((n = walker.nextNode())) textNodes.push(n);

    for (const node of textNodes) {
      const val = node.nodeValue;
      const hay = caseSensitive ? val : val.toLowerCase();
      let idx = hay.indexOf(needle);
      if (idx === -1) continue;

      const frag = document.createDocumentFragment();
      let cursor = 0;
      while (idx !== -1) {
        if (idx > cursor) frag.appendChild(document.createTextNode(val.slice(cursor, idx)));
        const mark = document.createElement('mark');
        mark.className = 'folio-find';
        mark.textContent = val.slice(idx, idx + needle.length);
        frag.appendChild(mark);
        findMarks.push(mark);
        cursor = idx + needle.length;
        idx = hay.indexOf(needle, cursor);
      }
      if (cursor < val.length) frag.appendChild(document.createTextNode(val.slice(cursor)));
      node.parentNode.replaceChild(frag, node);
    }

    if (findMarks.length > 0) {
      const clamped = Math.max(0, Math.min(targetIndex || 0, findMarks.length - 1));
      focusFind(clamped);
    }
    post('folioFindResult', { total: findMarks.length, current: findCurrent });
  }

  function focusFind(index) {
    if (!findMarks.length) return;
    if (findMarks[findCurrent]) findMarks[findCurrent].classList.remove('folio-find-current');
    findCurrent = ((index % findMarks.length) + findMarks.length) % findMarks.length;
    const mark = findMarks[findCurrent];
    // Auto-open collapsed <details> (e.g. frontmatter properties!) if match is inside
    let d = mark.closest('details');
    while (d) {
      d.open = true;
      if (d.id) {
        const btn = document.querySelector(`[data-toggle-panel="${d.id}"]`);
        if (btn) btn.setAttribute('aria-expanded', 'true');
      }
      d = d.parentElement?.closest('details');
    }
    mark.classList.add('folio-find-current');
    mark.scrollIntoView({ behavior: 'smooth', block: 'center' });
  }

  // ---- Quote citation extraction (⇧⌘C) ----
  function extractQuoteReference() {
    const sel = window.getSelection();
    const selectedText = sel ? sel.toString().trim() : '';
    let lineStart = null;
    let lineEnd = null;
    let heading = null;

    if (sel && sel.rangeCount > 0 && selectedText.length > 0) {
      const range = sel.getRangeAt(0);
      const startEl = (range.startContainer.nodeType === 1
        ? range.startContainer
        : range.startContainer.parentElement)?.closest('[data-line-start]');
      const endEl = (range.endContainer.nodeType === 1
        ? range.endContainer
        : range.endContainer.parentElement)?.closest('[data-line-end]');
      if (startEl) lineStart = parseInt(startEl.dataset.lineStart, 10) || null;
      if (endEl) lineEnd = parseInt(endEl.dataset.lineEnd, 10) || lineStart;

      // Find nearest preceding heading in document order
      const anchorEl = startEl || range.startContainer.parentElement;
      if (anchorEl) {
        const allHeadings = Array.from(document.querySelectorAll('#folio-root h1, #folio-root h2, #folio-root h3, #folio-root h4, #folio-root h5, #folio-root h6'));
        for (const h of allHeadings) {
          if (h === anchorEl || (h.compareDocumentPosition(anchorEl) & Node.DOCUMENT_POSITION_FOLLOWING)) {
            heading = h.textContent?.trim() || null;
          } else {
            break;
          }
        }
      }
    }

    post('folioQuoteRef', {
      text: selectedText,
      lineStart: lineStart,
      lineEnd: lineEnd,
      heading: heading
    });
  }

  // ---- Scroll memory ----
  let scrollTimer = null;
  window.addEventListener('scroll', () => {
    if (scrollTimer) return;
    scrollTimer = setTimeout(() => {
      scrollTimer = null;
      post('folioScroll', { y: window.scrollY });
    }, 100);
  }, { passive: true });

  // ---- Public bridge called from Swift ----
  window.Folio = {
    setTheme(cfg) {
      const root = document.documentElement;
      if (cfg.theme) root.setAttribute('data-theme', cfg.theme);
      if (cfg.fontFamily) root.style.setProperty('--font-family', cfg.fontFamily);
      if (cfg.fontSize) root.style.setProperty('--font-size', cfg.fontSize + 'px');
      if (cfg.columnWidth) {
        root.style.setProperty('--column-width', cfg.columnWidth === 'full' ? '100%' : cfg.columnWidth + 'px');
        root.style.setProperty('--horizontal-pad', cfg.columnWidth === 'full' ? '56px' : '32px');
      }
      renderMermaid();
      requestAnimationFrame(layoutBlocks);
    },

    setDocument(payload) {
      const root = document.getElementById('folio-root');
      if (!root) return;
      closeLightbox();
      clearFind();
      const preserveScroll = payload.preserveScroll ? window.scrollY : null;
      // Preserve rendered image heights across in-place reloads so an updated
      // `?v=` image above the viewport doesn't collapse to 0px and shift scroll.
      const prevImgHeights = new Map();
      if (preserveScroll !== null) {
        root.querySelectorAll('img').forEach((img) => {
          const base = (img.getAttribute('src') || '').split('?')[0];
          const h = img.getBoundingClientRect().height;
          if (base && h > 0) prevImgHeights.set(base, h);
        });
      }
      root.innerHTML = payload.html || '';
      if (prevImgHeights.size > 0) {
        root.querySelectorAll('img').forEach((img) => {
          const base = (img.getAttribute('src') || '').split('?')[0];
          const h = prevImgHeights.get(base);
          if (h && !img.complete) {
            img.style.minHeight = h + 'px';
            const clearMin = () => { img.style.minHeight = ''; };
            img.addEventListener('load', clearMin, { once: true });
            img.addEventListener('error', clearMin, { once: true });
          }
        });
      }
      wireInteractiveControls();
      layoutBlocks();
      if (payload.hasMermaid) renderMermaid();
      if (preserveScroll !== null) {
        window.scrollTo(0, preserveScroll);
      } else if (typeof payload.restoreScrollY === 'number') {
        window.scrollTo(0, payload.restoreScrollY);
      } else {
        window.scrollTo(0, 0);
      }
    },

    scrollToAnchor(anchor) {
      const el = document.querySelector(`[data-anchor="${anchor}"]`);
      if (el) el.scrollIntoView({ behavior: 'smooth', block: 'start' });
    },

    scrollToSlug(slug) {
      const el = document.getElementById(slug);
      if (el) el.scrollIntoView({ behavior: 'smooth', block: 'start' });
    },

    scrollBy(dx, dy) {
      window.scrollBy({ left: dx, top: dy, behavior: 'auto' });
    },

    scrollToEdge(top) {
      window.scrollTo({ top: top ? 0 : document.documentElement.scrollHeight, behavior: 'auto' });
    },

    find(query, caseSensitive, targetIndex) {
      runFind(query, !!caseSensitive, targetIndex || 0);
    },

    focusFind(index) {
      focusFind(index);
      post('folioFindResult', { total: findMarks.length, current: findCurrent });
    },

    clearFind() {
      clearFind();
    },

    extractQuoteReference() {
      extractQuoteReference();
    },

    closeLightbox() {
      closeLightbox();
    }
  };

  if (window.matchMedia) {
    window.matchMedia('(prefers-color-scheme: dark)').addEventListener('change', () => {
      renderMermaid();
    });
  }
})();
