/// The page the phone's browser shows. It has to work without internet access, so everything is inline.
enum PhonePage {
    static let policy = "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'self'; img-src data:; base-uri 'none'; form-action 'none'"

    private static let style = """
    :root{color-scheme:light dark;--bg:#f4f5f3;--card:#fff;--ink:#1a1f1c;--dim:#5c665f;--line:#dfe3de;--go:#0b6b4f;--on:#fff;--bad:#b3261e}
    @media(prefers-color-scheme:dark){:root{--bg:#131614;--card:#1d211f;--ink:#e9eeea;--dim:#a0aaa3;--line:#313733;--go:#5fd0a5;--on:#06281c;--bad:#ff9d94}}
    *{box-sizing:border-box}
    [hidden]{display:none!important}
    body{margin:0;background:var(--bg);color:var(--ink);font:16px/1.45 system-ui,sans-serif;padding:20px 16px 48px}
    main{max-width:560px;margin:auto}
    h1{font-size:22px;margin:4px 0 20px;overflow-wrap:anywhere}
    h2{font-size:16px;margin:28px 0 10px}
    .big{display:block;width:100%;min-height:56px;border:0;border-radius:14px;background:var(--go);color:var(--on);font:600 17px system-ui,sans-serif}
    .big:active{opacity:.8}
    .hint{color:var(--dim);font-size:14px;margin:8px 2px}
    ul{list-style:none;margin:0;padding:0;background:var(--card);border:1px solid var(--line);border-radius:14px;overflow:hidden}
    ul:empty{display:none}
    li{padding:12px 14px;border-top:1px solid var(--line)}
    li:first-child{border-top:0}
    .row{display:flex;gap:12px;align-items:center}
    .name{flex:1;min-width:0;overflow-wrap:anywhere}
    .meta{color:var(--dim);font-size:14px;font-variant-numeric:tabular-nums}
    .bad{color:var(--bad)}
    a.get,button.small{flex:none;min-height:44px;display:inline-flex;align-items:center;padding:0 16px;border-radius:10px;border:1px solid var(--line);background:none;color:var(--go);font:600 15px system-ui,sans-serif;text-decoration:none}
    progress{width:100%;height:6px;margin-top:8px;accent-color:var(--go)}
    :focus-visible{outline:3px solid var(--go);outline-offset:2px}
    """

    static let expired = """
    <!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width"><title>Ferry</title><style>\(style)</style>
    <main><h1>This link has stopped working</h1><p>Scan the QR code shown in Ferry on your Mac to connect again.</p></main></html>
    """

    static let html = """
    <!doctype html>
    <html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
    <title>Ferry</title><link rel="icon" href="data:,"><style>\(style)</style></head>
    <body><main>
    <h1 id="title">Connecting…</h1>
    <button class="big" id="pick">Send files to Mac</button>
    <input id="input" type="file" multiple hidden>
    <p class="hint" id="keep" hidden>Keep this page open until sending finishes.</p>
    <ul id="uploads" style="margin-top:12px"></ul>
    <h2>From your Mac</h2>
    <ul id="files"></ul>
    <p class="hint" id="empty">Nothing here yet. Add files in Ferry on your Mac and they’ll show up here.</p>
    <button class="small" id="all" hidden style="margin-top:12px">Download all</button>
    <p class="hint" id="warn" hidden>If the browser warns about the download, choose Keep. The file comes straight from your Mac.</p>
    </main>
    <script>
    const $ = id => document.getElementById(id);
    const el = (tag, cls, text) => { const e = document.createElement(tag); if (cls) e.className = cls; if (text != null) e.textContent = text; return e; };
    const size = n => { const u = ['bytes','KB','MB','GB','TB']; let i = 0; while (n >= 1000 && i < 4) { n /= 1000; i++; } return (i && n < 100 ? n.toFixed(1) : Math.round(n)) + ' ' + u[i]; };

    // Sending
    const queue = []; let busy = false;
    $('pick').onclick = () => $('input').click();
    $('input').onchange = () => { for (const f of $('input').files) add(f); $('input').value = ''; next(); };

    function add(file) {
      const li = el('li'), row = el('div', 'row'), text = el('div', 'name', file.name), meta = el('div', 'meta', 'Waiting');
      const button = el('button', 'small', 'Cancel'), bar = el('progress');
      bar.max = 1; bar.value = 0; bar.setAttribute('aria-label', 'Sending ' + file.name);
      text.append(meta); row.append(text, button); li.append(row, bar); $('uploads').prepend(li);
      const job = { file, meta, button, bar, state: 'waiting', xhr: null };
      button.onclick = () => {
        if (job.state === 'failed') { job.state = 'waiting'; show(job, 'Waiting', 'Cancel'); queue.push(job); next(); }
        else if (job.xhr) job.xhr.abort();
        else { job.state = 'failed'; queue.splice(queue.indexOf(job), 1); show(job, 'Cancelled', 'Try again', true); }
      };
      queue.push(job);
    }
    function show(job, text, button, bad) {
      job.meta.textContent = text; job.meta.classList.toggle('bad', !!bad);
      job.button.hidden = !button; if (button) job.button.textContent = button;
      job.bar.hidden = !button || !!bad;
    }
    function next() {
      if (busy || !queue.length) { $('keep').hidden = !busy; return; }
      busy = true; $('keep').hidden = false;
      const job = queue.shift(), xhr = job.xhr = new XMLHttpRequest();
      job.state = 'sending'; job.bar.value = 0;
      const total = size(job.file.size);
      show(job, '0% of ' + total, 'Cancel');
      xhr.open('PUT', 'upload?name=' + encodeURIComponent(job.file.name) + '&modified=' + (job.file.lastModified || 0));
      xhr.upload.onprogress = e => { if (e.lengthComputable && e.total) { job.bar.value = e.loaded / e.total; job.meta.textContent = Math.floor(100 * e.loaded / e.total) + '% of ' + total; } };
      const done = (ok, text) => { job.xhr = null; busy = false; job.state = ok ? 'done' : 'failed'; show(job, text, ok ? null : 'Try again', !ok); next(); };
      xhr.onload = () => xhr.status === 201 ? done(true, 'Sent · ' + total) : done(false, xhr.status === 404 ? 'This link has stopped working. Scan the code again.' : xhr.responseText || 'The Mac couldn’t save this file.');
      xhr.onerror = () => done(false, 'Lost the connection to the Mac.');
      xhr.onabort = () => done(false, 'Cancelled');
      xhr.send(job.file);
    }
    window.onbeforeunload = e => { if (busy) e.preventDefault(); };

    // Receiving
    let shown = '';
    const wait = ms => new Promise(r => setTimeout(r, ms));
    async function refresh() {
      try {
        const reply = await fetch('state');
        if (!reply.ok) throw 0;
        const state = await reply.json();
        $('title').textContent = 'Connected to ' + state.mac;
        const key = JSON.stringify(state.files);
        if (key !== shown) {
          shown = key;
          $('files').replaceChildren(...state.files.map(f => {
            const li = el('li', 'row'), name = el('div', 'name', f.name), link = el('a', 'get', 'Download');
            name.append(el('div', 'meta', size(f.size)));
            link.href = 'file/' + f.id; link.download = f.name; link.setAttribute('aria-label', 'Download ' + f.name);
            li.append(name, link); return li;
          }));
          $('empty').hidden = state.files.length > 0;
          $('warn').hidden = !state.files.length;
          $('all').hidden = state.files.length < 2;
        }
      } catch { $('title').textContent = 'Can’t reach your Mac'; }
    }
    $('all').onclick = async () => { for (const a of [...document.querySelectorAll('a.get')]) { a.click(); await wait(600); } };
    (async () => { for (;;) { if (!document.hidden) await refresh(); await wait(2000); } })();
    </script></body></html>
    """
}
