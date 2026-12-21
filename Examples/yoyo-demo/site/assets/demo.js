// Photon demo: helpers shared by the demo pages. Plain browser JavaScript, no libraries;
// everything is fetched from the Photon server that served this file.
(function () {
  'use strict';
  const P = window.Photon = {};
  const $ = P.$ = (selector, root) => (root || document).querySelector(selector);

  // ---------------------------------------------------------------- which server this is

  /// The machine behind this origin, from the host name: the same site runs on yoyo (a
  /// Raspberry Pi on a tailnet), on lumen (a small public droplet) and anywhere else.
  /// `limited`: a public HTTPS origin, where the pages keep their own traffic small.
  P.host = (function () {
    const name = location.hostname;
    const secure = location.protocol === 'https:';
    let host;
    if (/^yoyo(\.|$)/.test(name) || name === '100.120.94.53') {
      host = { id: 'yoyo', name: 'yoyo',
        machine: 'a Raspberry Pi 5 (4 cores, aarch64, Debian 13)',
        network: 'on a private tailnet',
        serves: 'cleartext HTTP/1.1 and HTTP/2 with prior knowledge (h2c); no TLS, so no HTTP/3' };
    } else if (/^haley(\.|$)/.test(name) || name === '100.122.14.61') {
      host = { id: 'haley', name: 'haley',
        machine: 'a Raspberry Pi Zero 2 W (4 × 1 GHz Cortex-A53, 512 MB, aarch64, Debian 13)',
        network: 'on a private tailnet, over 2.4 GHz Wi-Fi',
        serves: 'cleartext HTTP/1.1 and HTTP/2 with prior knowledge (h2c), from the PhotonHTTP .deb package' };
    } else if (name === 'photon-demo.sstools.co') {
      host = { id: 'lumen', name: 'lumen',
        machine: 'a DigitalOcean droplet (1 vCPU, 512 MB, x86_64, Ubuntu 24.04)',
        network: 'on the public internet',
        serves: 'HTTPS with HTTP/1.1, HTTP/2 and HTTP/3, as one of several sites on one Photon (virtual hosts), ' +
          'so the counters here cover every site it serves' };
    } else {
      host = { id: 'generic', name: 'this server', machine: '', network: '',
        serves: secure ? 'HTTPS' : 'cleartext HTTP' };
    }
    host.secure = secure;
    host.limited = secure && host.id !== 'yoyo';
    host.sentence = host.id === 'generic'
      ? 'This server (' + location.host + ') serves ' + host.serves + '.'
      : 'This is ' + host.name + ': ' + host.machine + ' ' + host.network + ', serving ' + host.serves + '.';
    return host;
  })();

  /// What one browser may send from these pages: unbounded-ish on a private host, small on
  /// a public one (a droplet has a monthly transfer quota and one core that others share).
  P.limits = P.host.id === 'haley'
    ? { requests: 20000, inFlight: 32, bytes: 64 * 1048576,
        why: 'haley is a Pi Zero 2 W on Wi-Fi that also runs other services, so one run is capped at ' +
          '20,000 requests, 32 in flight and 64 MiB of responses.' }
    : P.host.limited
    ? { requests: 5000, inFlight: 16, bytes: 32 * 1048576,
        why: 'This copy runs on a small public server with a monthly transfer quota, so one run is capped at ' +
          '5,000 requests, 16 in flight and 32 MiB of responses.' }
    : { requests: 200000, inFlight: 256, bytes: Infinity, why: '' };

  // ---------------------------------------------------------------- page chrome

  const PAGES = [
    ['/', 'Live'],
    ['/load/', 'Load test'],
    ['/playground/', 'Playground'],
    ['/bench/', 'Bench fixtures'],
  ];

  /// Adds the header and footer, names the machine in the title and fills every
  /// [data-host] element with the sentence describing it. `current` is this page's path in PAGES.
  P.chrome = function (current) {
    if (P.host.id !== 'generic') document.title = document.title.replace(/^Photon:/, 'Photon on ' + P.host.name + ':');
    for (const element of document.querySelectorAll('[data-host]')) element.textContent = P.host.sentence;
    const header = document.createElement('header');
    header.className = 'site-header';
    header.innerHTML =
      '<div class="wrap header-inner">' +
      '<a class="brand" href="/"><img src="/assets/favicon.png" alt=""><span><b>Photon</b>HTTP</span>' +
      (P.host.id === 'generic' ? '' : '<small>on ' + P.escape(P.host.name) + '</small>') + '</a>' +
      '<nav class="top-nav">' +
      PAGES.map(([href, name]) =>
        '<a href="' + href + '"' + (href === current ? ' aria-current="page"' : '') + '>' + name + '</a>').join('') +
      '</nav></div>';
    document.body.prepend(header);
    const footer = document.createElement('footer');
    footer.className = 'site-footer';
    footer.innerHTML = '<div class="wrap">Served by the stock <code>photon</code> binary from static files and one ' +
      '<code>http-config.json</code> (source: <code>Examples/yoyo-demo</code>). ' +
      'Project site: <a href="https://photon-http.sstools.co/">photon-http.sstools.co</a>.</div>';
    document.body.append(footer);
  };

  P.escape = function (text) {
    return String(text).replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]));
  };

  // ---------------------------------------------------------------- formatting

  /// 1234567 -> "1.23M"; small numbers keep their digits.
  P.count = function (n) {
    if (!isFinite(n)) return '–';
    const a = Math.abs(n);
    if (a >= 1e9) return (n / 1e9).toFixed(2) + 'G';
    if (a >= 1e6) return (n / 1e6).toFixed(2) + 'M';
    if (a >= 1e4) return (n / 1e3).toFixed(1) + 'k';
    return a >= 100 || Number.isInteger(n) ? Math.round(n).toLocaleString('en-US') : n.toFixed(1);
  };

  /// Bytes as "626 B", "100 KiB", "1.00 MiB".
  P.bytes = function (n) {
    if (n == null || !isFinite(n)) return '–';
    if (n < 1024) return Math.round(n) + ' B';
    const units = ['KiB', 'MiB', 'GiB', 'TiB'];
    let value = n / 1024, unit = 0;
    while (value >= 1024 && unit < units.length - 1) { value /= 1024; unit++; }
    return (value >= 100 ? value.toFixed(0) : value >= 10 ? value.toFixed(1) : value.toFixed(2)) + ' ' + units[unit];
  };

  /// Seconds as "38 µs", "1.2 ms", "2.10 s".
  P.duration = function (seconds) {
    if (seconds == null || !isFinite(seconds)) return '–';
    const us = seconds * 1e6;
    if (us < 1) return '<1 µs';
    if (us < 1000) return (us < 10 ? us.toFixed(1) : us.toFixed(0)) + ' µs';
    const ms = us / 1000;
    if (ms < 1000) return (ms < 10 ? ms.toFixed(2) : ms < 100 ? ms.toFixed(1) : ms.toFixed(0)) + ' ms';
    return (ms / 1000).toFixed(2) + ' s';
  };

  // ---------------------------------------------------------------- /metrics

  /// Where http-config.json serves the Prometheus text ("accessLog": {"metrics": "/metrics"}).
  P.metricsPath = '/metrics';

  /// The server's latency buckets: bucket k counts requests that took (2^(k-1), 2^k] µs,
  /// k = 0...23, and bucket 24 everything slower (Sources/AccessLog/AccessLogMetrics.swift).
  P.BUCKETS = 25;
  P.bucketBound = (k) => (k >= P.BUCKETS - 1 ? Infinity : Math.pow(2, k) / 1e6);   // seconds
  P.bucketOf = function (seconds) {
    const us = seconds * 1e6;
    if (us <= 1) return 0;
    return Math.min(Math.ceil(Math.log2(us) - 1e-9), P.BUCKETS - 1);
  };
  P.bucketLabel = function (k) {
    if (k >= P.BUCKETS - 1) return '> 8.4 s';
    const us = Math.pow(2, k);
    if (us < 1000) return '≤ ' + us + ' µs';
    const ms = us / 1000;
    if (ms < 1000) return '≤ ' + (ms < 10 ? ms.toFixed(1) : ms.toFixed(0)) + ' ms';
    return '≤ ' + (ms / 1000).toFixed(1) + ' s';
  };

  /// Parses the Prometheus text into plain numbers. `latency` holds per-bucket counts (not
  /// cumulative, unlike the text).
  P.parseMetrics = function (text) {
    const m = {
      classes: [0, 0, 0, 0, 0], requestBytes: 0, responseBytes: 0,
      latency: new Array(P.BUCKETS).fill(0), latencySum: 0, latencyCount: 0,
      opened: 0, open: 0, logDropped: 0, requests: 0,
    };
    const cumulative = [];
    for (const line of text.split('\n')) {
      if (!line || line[0] === '#') continue;
      const space = line.lastIndexOf(' ');
      const key = line.slice(0, space);
      const value = Number(line.slice(space + 1));
      let match;
      if ((match = /^sws_http_responses_total\{class="(\d)xx"\}$/.exec(key))) m.classes[match[1] - 1] = value;
      else if (/^sws_http_request_duration_seconds_bucket\{/.test(key)) cumulative.push(value);
      else if (key === 'sws_http_request_duration_seconds_sum') m.latencySum = value;
      else if (key === 'sws_http_request_duration_seconds_count') m.latencyCount = value;
      else if (key === 'sws_http_request_body_bytes_total') m.requestBytes = value;
      else if (key === 'sws_http_response_body_bytes_total') m.responseBytes = value;
      else if (key === 'sws_connections_opened_total') m.opened = value;
      else if (key === 'sws_connections_open') m.open = value;
      else if (key === 'sws_access_log_lines_dropped_total') m.logDropped = value;
    }
    for (let k = 0; k < P.BUCKETS && k < cumulative.length; k++) {
      m.latency[k] = cumulative[k] - (k > 0 ? cumulative[k - 1] : 0);
    }
    m.requests = m.classes.reduce((a, b) => a + b, 0);
    return m;
  };

  /// One scrape. Resolves to the parsed metrics with `at` (performance.now(), ms).
  P.scrape = async function () {
    const response = await fetch(P.metricsPath, { cache: 'no-store' });
    if (!response.ok) throw new Error(P.metricsPath + ' answered ' + response.status);
    const m = P.parseMetrics(await response.text());
    m.at = performance.now();
    return m;
  };

  /// What happened between two scrapes (`before` may be null: since the server started).
  P.delta = function (after, before) {
    const zero = { classes: [0, 0, 0, 0, 0], requestBytes: 0, responseBytes: 0, latency: new Array(P.BUCKETS).fill(0),
      latencySum: 0, latencyCount: 0, opened: 0, requests: 0, at: after.at };
    const b = before || zero;
    return {
      classes: after.classes.map((v, i) => Math.max(0, v - b.classes[i])),
      requests: Math.max(0, after.requests - b.requests),
      responseBytes: Math.max(0, after.responseBytes - b.responseBytes),
      latency: after.latency.map((v, i) => Math.max(0, v - b.latency[i])),
      latencySum: Math.max(0, after.latencySum - b.latencySum),
      latencyCount: Math.max(0, after.latencyCount - b.latencyCount),
      opened: Math.max(0, after.opened - b.opened),
      seconds: (after.at - b.at) / 1000,
    };
  };

  /// The q-quantile (0...1) of per-bucket counts, in seconds: the bucket is found exactly, the
  /// position inside it is interpolated on the log scale. null when there are no samples.
  P.quantile = function (counts, q) {
    const total = counts.reduce((a, b) => a + b, 0);
    if (total === 0) return null;
    const target = q * total;
    let seen = 0;
    for (let k = 0; k < counts.length; k++) {
      if (counts[k] === 0) continue;
      if (seen + counts[k] >= target) {
        if (k === 0) return 1e-6;
        if (k >= P.BUCKETS - 1) return P.bucketBound(P.BUCKETS - 2);
        const fraction = (target - seen) / counts[k];
        return P.bucketBound(k - 1) * Math.pow(2, fraction);
      }
      seen += counts[k];
    }
    return P.bucketBound(P.BUCKETS - 2);
  };

  /// The q-quantile of an ascending array of numbers.
  P.percentile = function (sorted, q) {
    if (sorted.length === 0) return null;
    return sorted[Math.min(sorted.length - 1, Math.max(0, Math.ceil(q * sorted.length) - 1))];
  };

  // ---------------------------------------------------------------- charts

  /// Horizontal bars. rows: [{name, value, label}] (label defaults to the count).
  P.bars = function (element, rows) {
    const max = Math.max(1, ...rows.map((row) => row.value));
    element.classList.add('bars');
    element.innerHTML = rows.map((row) =>
      '<div class="row' + (row.value ? '' : ' empty') + '"><span class="name">' + P.escape(row.name) + '</span>' +
      '<span class="track"><span class="fill" style="display:block;width:' + (100 * row.value / max).toFixed(2) + '%"></span></span>' +
      '<span class="count">' + P.escape(row.label != null ? row.label : P.count(row.value)) + '</span></div>').join('');
  };

  /// The latency histogram of `counts` (per bucket), showing buckets `from`...`to` (defaults:
  /// the non-empty span, at least 6 rows) so two histograms can share one scale.
  P.histogram = function (element, counts, from, to) {
    const span = P.span([counts]);
    if (from == null) from = span[0];
    if (to == null) to = span[1];
    const total = counts.reduce((a, b) => a + b, 0);
    const rows = [];
    for (let k = from; k <= to; k++) {
      rows.push({ name: P.bucketLabel(k), value: counts[k],
        label: counts[k] ? P.count(counts[k]) + (total ? ' · ' + (100 * counts[k] / total).toFixed(counts[k] / total < 0.1 ? 1 : 0) + '%' : '') : '' });
    }
    P.bars(element, rows);
  };

  /// [first, last] bucket that is non-empty in any of the histograms, widened to 6 rows.
  P.span = function (histograms) {
    let first = P.BUCKETS, last = -1;
    for (const counts of histograms) {
      counts.forEach((value, k) => { if (value) { first = Math.min(first, k); last = Math.max(last, k); } });
    }
    if (last < 0) { first = 4; last = 9; }
    while (last - first < 5) { if (first > 0) first--; if (last - first < 5 && last < P.BUCKETS - 1) last++; }
    return [first, last];
  };

  /// A line chart of `values` (oldest first) in an <svg class="chart">, scaled to `max`.
  P.sparkline = function (svg, values, max) {
    const width = 600, height = 120, pad = 4;
    svg.setAttribute('viewBox', '0 0 ' + width + ' ' + height);
    svg.setAttribute('preserveAspectRatio', 'none');
    const top = Math.max(max || 0, 1e-9);
    const n = Math.max(values.length, 2);
    const x = (i) => (width * i / (n - 1)).toFixed(1);
    const y = (v) => (height - pad - (height - 2 * pad) * Math.min(v, top) / top).toFixed(1);
    let line = '';
    values.forEach((v, i) => { line += (i ? ' L' : 'M') + x(i) + ' ' + y(v); });
    const area = values.length > 1 ? line + ' L' + x(values.length - 1) + ' ' + height + ' L0 ' + height + ' Z' : '';
    svg.innerHTML =
      '<line class="axis" x1="0" x2="' + width + '" y1="' + (height - 0.5) + '" y2="' + (height - 0.5) + '"/>' +
      (area ? '<path class="area" d="' + area + '"/>' : '') +
      (line ? '<path class="line" d="' + line + '"/>' : '');
  };

  // ---------------------------------------------------------------- load

  /// Sends `total` GETs for `url`, `concurrency` at a time, reading every body. The browser
  /// cache is bypassed (cache: "no-store"), so each one reaches the server. Resolves to
  /// {completed, errors, bytes, seconds, total: [ms ascending], ttfb: [ms ascending]}.
  P.runLoad = async function (options) {
    const { url, total, concurrency, signal, onProgress } = options;
    const totals = [], ttfbs = [];
    let next = 0, errors = 0, bytes = 0, lastReport = 0;
    const started = performance.now();
    const worker = async () => {
      while (next < total && !(signal && signal.aborted)) {
        next++;
        const t0 = performance.now();
        try {
          const response = await fetch(url, { cache: 'no-store', signal });
          const t1 = performance.now();
          const body = await response.arrayBuffer();
          const t2 = performance.now();
          if (response.ok) { ttfbs.push(t1 - t0); totals.push(t2 - t0); bytes += body.byteLength; } else { errors++; }
        } catch (error) {
          if (signal && signal.aborted) break;
          errors++;
        }
        const now = performance.now();
        if (onProgress && now - lastReport > 100) { lastReport = now; onProgress(totals.length + errors, total); }
      }
    };
    await Promise.all(Array.from({ length: Math.max(1, Math.min(concurrency, total)) }, worker));
    const seconds = (performance.now() - started) / 1000;
    if (onProgress) onProgress(totals.length + errors, total);
    const ascending = (a, b) => a - b;
    return { completed: totals.length, errors, bytes, seconds, total: totals.sort(ascending), ttfb: ttfbs.sort(ascending) };
  };

  /// The protocol the browser used for the newest request to `url` ("http/1.1", "h2", "h3"),
  /// from Resource Timing; "" when the browser does not say.
  P.protocolOf = function (url) {
    const entries = performance.getEntriesByName(new URL(url, location.href).href, 'resource');
    return entries.length ? entries[entries.length - 1].nextHopProtocol || '' : '';
  };

  // ---------------------------------------------------------------- one request, shown

  const REASONS = { 200: 'OK', 206: 'Partial Content', 301: 'Moved Permanently', 304: 'Not Modified', 400: 'Bad Request',
    401: 'Unauthorized', 403: 'Forbidden', 404: 'Not Found', 405: 'Method Not Allowed', 412: 'Precondition Failed',
    416: 'Range Not Satisfiable', 421: 'Misdirected Request', 429: 'Too Many Requests' };

  /// Sends one request and returns {response, text, html}: `html` is a transcript (request
  /// line and the headers this page set, status line, every response header, and what
  /// arrived) for a <pre>. `options`: method, headers, body: "text" | "discard" | "none".
  P.exchange = async function (url, options) {
    options = options || {};
    const method = options.method || 'GET';
    const headers = options.headers || {};
    const absolute = new URL(url, location.href);
    performance.clearResourceTimings();
    const t0 = performance.now();
    const response = await fetch(url, { method, headers, cache: 'no-store', credentials: 'omit' });
    const t1 = performance.now();
    const buffer = await response.arrayBuffer();
    const t2 = performance.now();
    await new Promise((resolve) => setTimeout(resolve, 40));   // Resource Timing entries are queued
    let entries = performance.getEntriesByName(absolute.href, 'resource');
    if (!entries.length && response.url) entries = performance.getEntriesByName(response.url, 'resource');
    const entry = entries.length ? entries[entries.length - 1] : null;
    const protocol = entry && entry.nextHopProtocol ? entry.nextHopProtocol : '';
    const version = protocol === 'h2' ? 'HTTP/2' : protocol === 'h3' ? 'HTTP/3' : protocol ? protocol.toUpperCase() : 'HTTP';

    const e = P.escape;
    let html = '<span class="dim">&gt;</span> <span class="hl">' + e(method) + ' ' + e(absolute.pathname + absolute.search) + '</span>\n';
    for (const name of Object.keys(headers)) html += '<span class="dim">&gt;</span> ' + e(name.toLowerCase()) + ': ' + e(headers[name]) + '\n';
    if (response.redirected) {
      html += '<span class="dim">  (redirected; the browser followed it to ' + e(new URL(response.url).pathname) + ')</span>\n';
    }
    const klass = response.status < 300 ? 'ok' : response.status < 400 ? 'hl' : response.status < 500 ? 'warn' : 'err';
    html += '<span class="dim">&lt;</span> <span class="' + klass + '">' + e(version) + ' ' + response.status + ' ' +
      e(response.statusText || REASONS[response.status] || '') + '</span>\n';
    for (const [name, value] of response.headers) html += '<span class="dim">&lt;</span> ' + e(name) + ': ' + e(value) + '\n';

    let summary = P.bytes(buffer.byteLength) + ' of body';
    if (entry && entry.encodedBodySize && entry.encodedBodySize !== buffer.byteLength) {
      summary += ' (' + P.bytes(entry.encodedBodySize) + ' on the wire, ' +
        (100 * (1 - entry.encodedBodySize / buffer.byteLength)).toFixed(0) + '% smaller)';
    }
    summary += ' · headers after ' + P.duration((t1 - t0) / 1000) + ', done after ' + P.duration((t2 - t0) / 1000);
    html += '<span class="dim">  ' + e(summary) + '</span>\n';

    let text = null;
    const type = response.headers.get('content-type') || '';
    if (options.body !== 'discard' && buffer.byteLength && /^text\/|json|xml/.test(type)) {
      text = new TextDecoder().decode(buffer);
      if (options.body !== 'none') {
        const lines = text.replace(/\n+$/, '').split('\n');
        let preview = lines.slice(0, 4).join('\n');
        if (preview.length > 240) preview = preview.slice(0, 240);
        if (preview.length < text.replace(/\n+$/, '').length) preview += ' …';
        html += '\n<span class="dim">' + e(preview) + '</span>\n';
      }
    }
    return { response, text, html, entry, bytes: buffer.byteLength, seconds: (t2 - t0) / 1000 };
  };
})();
