const statusEl = document.getElementById('status');
const pageInfoEl = document.getElementById('page-info');
const zoomInfoEl = document.getElementById('zoom-info');
const viewport = document.getElementById('viewport');
const searchInput = document.getElementById('search');
const btnDark = document.getElementById('btn-dark');
const btnAuto = document.getElementById('btn-auto');

let pdfium = null;
let docPtr = 0;
let docBufPtr = 0;
let pageCount = 0;
let scale = 1.25;
let autoScrollId = 0;
let autoScrollSpeed = 1.2;
let lastGTime = 0;
let pageEls = [];
let rendered = new Set();

function setStatus(text) { statusEl.textContent = text; }
function showMessage(html) { viewport.innerHTML = `<div id="msg">${html}</div>`; }

async function loadPdfium() {
  const mod = await import('zawra://pdf/pdfium.browser.js');
  const wasmResp = await fetch('zawra://pdf/pdfium.wasm');
  if (!wasmResp.ok) throw new Error(`Missing pdfium.wasm (${wasmResp.status}). Run tools/fetch_pdfium.sh.`);
  const wasmBinary = await wasmResp.arrayBuffer();
  const instance = await mod.init({ wasmBinary });
  instance.PDFiumExt_Init();
  return instance;
}

function renderPage(idx) {
  if (!pdfium || !docPtr || rendered.has(idx)) return;
  rendered.add(idx);
  const page = pdfium.FPDF_LoadPage(docPtr, idx);
  if (!page) return;
  try {
    const dpr = Math.min(window.devicePixelRatio || 1, 2);
    const w = Math.max(1, Math.round(pdfium.FPDF_GetPageWidthF(page) * scale));
    const h = Math.max(1, Math.round(pdfium.FPDF_GetPageHeightF(page) * scale));
    const pw = Math.round(w * dpr);
    const ph = Math.round(h * dpr);
    const wrap = pageEls[idx];
    wrap.style.width = w + 'px';
    wrap.style.height = h + 'px';
    let canvas = wrap.querySelector('canvas');
    if (!canvas) {
      canvas = document.createElement('canvas');
      wrap.appendChild(canvas);
    }
    canvas.width = pw;
    canvas.height = ph;
    canvas.style.width = w + 'px';
    canvas.style.height = h + 'px';

    const byteLen = pw * ph * 4;
    const bufPtr = pdfium.pdfium.wasmExports.malloc(byteLen);
    if (!bufPtr) return;
    try {
      const bmp = pdfium.FPDFBitmap_CreateEx(pw, ph, 4, bufPtr, pw * 4); // BGRA
      if (!bmp) return;
      try {
        pdfium.FPDFBitmap_FillRect(bmp, 0, 0, pw, ph, 0xFFFFFFFF);
        pdfium.FPDF_RenderPageBitmap(bmp, page, 0, 0, pw, ph, 0, 0x01);
        const bgra = new Uint8ClampedArray(pdfium.pdfium.HEAPU8.buffer, bufPtr, byteLen);
        const rgba = new Uint8ClampedArray(byteLen);
        for (let i = 0; i < byteLen; i += 4) {
          rgba[i] = bgra[i + 2];
          rgba[i + 1] = bgra[i + 1];
          rgba[i + 2] = bgra[i];
          rgba[i + 3] = bgra[i + 3];
        }
        const ctx = canvas.getContext('2d');
        ctx.putImageData(new ImageData(rgba, pw, ph), 0, 0);
      } finally {
        pdfium.FPDFBitmap_Destroy(bmp);
      }
    } finally {
      pdfium.pdfium.wasmExports.free(bufPtr);
    }
  } finally {
    pdfium.FPDF_ClosePage(page);
  }
}

function updateVisiblePages() {
  if (!pageCount) return;
  const top = viewport.scrollTop - 600;
  const bot = viewport.scrollTop + viewport.clientHeight + 900;
  let current = 1;
  for (let i = 0; i < pageEls.length; i++) {
    const el = pageEls[i];
    const y0 = el.offsetTop;
    const y1 = y0 + el.offsetHeight;
    if (y0 <= viewport.scrollTop + 80) current = i + 1;
    if (y1 >= top && y0 <= bot) renderPage(i);
  }
  pageInfoEl.textContent = `${current} / ${pageCount}`;
}

function rebuildLayout() {
  rendered.clear();
  viewport.innerHTML = '';
  pageEls = [];
  zoomInfoEl.textContent = `${Math.round(scale * 100)}%`;
  for (let i = 0; i < pageCount; i++) {
    const page = pdfium.FPDF_LoadPage(docPtr, i);
    let w = 612 * scale, h = 792 * scale;
    if (page) {
      w = Math.max(1, Math.round(pdfium.FPDF_GetPageWidthF(page) * scale));
      h = Math.max(1, Math.round(pdfium.FPDF_GetPageHeightF(page) * scale));
      pdfium.FPDF_ClosePage(page);
    }
    const wrap = document.createElement('div');
    wrap.className = 'page-wrap';
    wrap.style.width = w + 'px';
    wrap.style.height = h + 'px';
    viewport.appendChild(wrap);
    pageEls.push(wrap);
  }
  updateVisiblePages();
}

function toggleAutoscroll() {
  if (autoScrollId) {
    cancelAnimationFrame(autoScrollId);
    autoScrollId = 0;
    btnAuto.classList.remove('active');
    return;
  }
  btnAuto.classList.add('active');
  const tick = () => {
    viewport.scrollTop += autoScrollSpeed;
    autoScrollId = requestAnimationFrame(tick);
  };
  autoScrollId = requestAnimationFrame(tick);
}

viewport.addEventListener('scroll', updateVisiblePages, { passive: true });
document.getElementById('btn-zin').onclick = () => { scale = Math.min(4, +(scale + 0.2).toFixed(2)); rebuildLayout(); };
document.getElementById('btn-zout').onclick = () => { scale = Math.max(0.4, +(scale - 0.2).toFixed(2)); rebuildLayout(); };
document.getElementById('btn-prev').onclick = () => { viewport.scrollBy(0, -viewport.clientHeight * 0.85); };
document.getElementById('btn-next').onclick = () => { viewport.scrollBy(0, viewport.clientHeight * 0.85); };
btnDark.onclick = () => { document.body.classList.toggle('dark-pages'); btnDark.classList.toggle('active'); };
btnAuto.onclick = toggleAutoscroll;

window.addEventListener('keydown', (e) => {
  if (document.activeElement === searchInput) {
    if (e.key === 'Escape') { searchInput.blur(); }
    return;
  }
  if (e.key === 'j') { viewport.scrollBy(0, 72); e.preventDefault(); }
  else if (e.key === 'k') { viewport.scrollBy(0, -72); e.preventDefault(); }
  else if (e.key === 'd' && e.ctrlKey) { viewport.scrollBy(0, viewport.clientHeight * 0.5); e.preventDefault(); }
  else if (e.key === 'u' && e.ctrlKey) { viewport.scrollBy(0, -viewport.clientHeight * 0.5); e.preventDefault(); }
  else if (e.key === 'g' && !e.shiftKey) {
    const now = performance.now();
    if (now - lastGTime < 350) viewport.scrollTo(0, 0);
    lastGTime = now;
  } else if (e.key === 'G') { viewport.scrollTo(0, viewport.scrollHeight); }
  else if (e.key === '+') { scale = Math.min(4, +(scale + 0.2).toFixed(2)); rebuildLayout(); }
  else if (e.key === '-') { scale = Math.max(0.4, +(scale - 0.2).toFixed(2)); rebuildLayout(); }
  else if (e.key === '0') { scale = 1.25; rebuildLayout(); }
  else if (e.key === 'i') { btnDark.click(); }
  else if (e.key === 'a') { toggleAutoscroll(); }
  else if (e.key === '/') { searchInput.focus(); searchInput.select(); e.preventDefault(); }
});

async function main() {
  const params = new URLSearchParams(location.search);
  const docId = params.get('id');
  const src = params.get('src');
  const name = params.get('name');
  const target = docId ? `zawra://pdf/doc?id=${encodeURIComponent(docId)}` : src;
  if (!target) {
    showMessage('No PDF document specified. Open any <strong>.pdf</strong> URL or local file.');
    setStatus('Idle');
    return;
  }
  try {
    pdfium = await loadPdfium();
    setStatus('Fetching document...');
    const resp = await fetch(target);
    if (!resp.ok) throw new Error(`Failed to load PDF (${resp.status})`);
    const bytes = new Uint8Array(await resp.arrayBuffer());
    docBufPtr = pdfium.pdfium.wasmExports.malloc(bytes.length);
    if (!docBufPtr) throw new Error('WASM OOM allocating PDF buffer');
    pdfium.pdfium.HEAPU8.set(bytes, docBufPtr);
    docPtr = pdfium.FPDF_LoadMemDocument(docBufPtr, bytes.length, 0);
    if (!docPtr) throw new Error('PDFium could not parse document (encrypted or invalid PDF)');
    pageCount = pdfium.FPDF_GetPageCount(docPtr);
    document.title = (name || (src ? src.split('/').pop() : 'Document')) + ' — Zawra PDF';
    setStatus(`${pageCount} page${pageCount === 1 ? '' : 's'} · ${(bytes.length / 1024).toFixed(1)} KB`);
    rebuildLayout();
  } catch (err) {
    console.error('[ZAWRA-PDF]', err);
    showMessage(`<strong>PDF Viewer Error:</strong> ${String(err.message || err)}`);
    setStatus('Error');
  }
}
main();
