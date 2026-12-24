const el = (id) => document.getElementById(id);
let recordings = [];
let selected = null;
let detailUpdating = false;

const pathFor = (item) => `/api/library/${item.group}/${item.key}`;
const statusFor = (item, processing) => {
  if (processing?.[0] === item.group && processing?.[1] === item.key) return "Processing on the Mac mini";
  if (item.failed) return "Processing failed";
  if (item.transcript && item.summary) return "Ready";
  return "Queued on the Mac mini";
};
let activeJob;
let listSignature;
let matches = [];
let searchError = "";
let searchSequence = 0;
let searchTimer;

function renderList() {
  const term = el("search").value.trim().toLowerCase();
  const rows = term ? matches : recordings;
  const signature = JSON.stringify([rows, activeJob, term, searchError]);
  if (signature === listSignature) return;
  listSignature = signature;
  el("recordings").replaceChildren(...rows.map((item) => {
    const row = document.createElement("li");
    const button = document.createElement("button");
    button.textContent = item.name;
    const meta = document.createElement("small");
    const date = new Date(item.timestamp * 1000).toLocaleString(undefined, {dateStyle: "medium", timeStyle: "short"});
    meta.textContent = `${item.group === "imports" ? "Import" : "Pocket"} · ${date} · ${statusFor(item, activeJob)}`;
    button.append(meta);
    if (item.match) {
      const excerpt = document.createElement("small");
      excerpt.textContent = item.match;
      button.append(excerpt);
    }
    button.addEventListener("click", () => show(item));
    row.append(button);
    return row;
  }));
  el("empty").hidden = rows.length > 0;
  el("empty").textContent = term
    ? searchError || "No matching recordings."
    : "Import an audio file or sync your Pocket to get started.";
}

async function request(url, options) {
  const response = await fetch(url, options);
  if (!response.ok) {
    const body = await response.json().catch(() => null);
    throw new Error(body?.detail || `The Mac mini returned HTTP ${response.status}.`);
  }
  return response;
}

function action(url, data) {
  return request(url, {
    method: "POST",
    headers: {"X-Pocket-Action": "1", "Content-Type": "application/json"},
    body: data === undefined ? undefined : JSON.stringify(data),
  });
}

async function renderDetail(item) {
  el("processing").textContent = statusFor(item, activeJob) + (item.speakers ? " · Speaker labels" : "");
  el("ask").hidden = !item.transcript;
  const signature = JSON.stringify([item.group, item.key, item.failed, item.summary, item.transcript, item.export]);
  if (el("links").dataset.signature === signature || detailUpdating) return;
  detailUpdating = true;
  const base = pathFor(item);
  try {
    const links = [];
    for (const kind of ["audio", "summary", "transcript"]) {
      if (kind !== "audio" && !item[kind]) {
        el(kind).hidden = true;
        continue;
      }
      if (kind !== "audio") {
        const response = await request(`${base}/${kind}`);
        const content = await response.text();
        if (selected !== base) return;
        el(kind).querySelector("pre").textContent = content;
        el(kind).hidden = false;
      }
      const link = document.createElement("a");
      link.className = "button";
      link.href = `${base}/${kind}?download=true`;
      link.textContent = `Save ${kind}`;
      links.push(link);
    }
    if (item.export) {
      const link = document.createElement("a");
      link.className = "button";
      link.href = `${base}/export?download=true`;
      link.textContent = "Save Markdown";
      links.push(link);
    }
    if (item.failed) {
      const retry = document.createElement("button");
      retry.textContent = "Retry processing";
      retry.addEventListener("click", async () => {
        retry.disabled = true;
        try {
          await action(`${base}/retry`);
          await refresh();
        } catch (error) {
          el("processing").textContent = error.message;
          retry.disabled = false;
        }
      });
      links.push(retry);
    }
    if (selected === base) {
      el("links").replaceChildren(...links);
      el("links").dataset.signature = signature;
    }
  } finally {
    detailUpdating = false;
  }
}

function show(item) {
  selected = pathFor(item);
  el("library").hidden = true;
  el("detail").hidden = false;
  el("title").textContent = item.name;
  el("audio").src = `${selected}/audio`;
  el("links").replaceChildren();
  el("links").dataset.signature = "";
  el("summary").hidden = true;
  el("transcript").hidden = true;
  el("ask").open = false;
  el("notes").open = false;
  el("answer").textContent = "";
  el("question").value = "";
  el("notes-text").value = "";
  el("notes-text").disabled = true;
  el("notes-status").textContent = "";
  const current = selected;
  request(`${current}/notes`)
    .then((response) => response.json())
    .then(({notes}) => {
      if (selected !== current) return;
      el("notes-text").value = notes;
      el("notes-text").disabled = false;
    })
    .catch((error) => { if (selected === current) el("notes-status").textContent = error.message; });
  el("back").focus();
  renderDetail(item).catch((error) => { el("processing").textContent = error.message; });
}

el("back").addEventListener("click", () => {
  selected = null;
  el("audio").removeAttribute("src");
  el("audio").load();
  el("detail").hidden = true;
  el("library").hidden = false;
  el("search").focus();
});
el("search").addEventListener("input", () => {
  clearTimeout(searchTimer);
  const sequence = ++searchSequence;
  const query = el("search").value.trim();
  if (!query) {
    renderList();
    return;
  }
  searchTimer = setTimeout(async () => {
    try {
      const response = await request(`/api/search?q=${encodeURIComponent(query)}`);
      const rows = await response.json();
      if (sequence !== searchSequence) return;
      matches = rows;
      searchError = "";
    } catch (error) {
      if (sequence !== searchSequence) return;
      matches = [];
      searchError = error.message;
    }
    renderList();
  }, 250);
});

async function refresh() {
  try {
    const response = await request("/api/library");
    const data = await response.json();
    recordings = data.recordings;
    activeJob = data.processing;
    el("sync").disabled = !data.configured || ["running", "queued"].includes(data.sync);
    el("status").textContent = data.configured
      ? data.sync_message || "Mac mini connected"
      : "Pair your Pocket on the Mac mini to enable sync.";
    renderList();
    const item = recordings.find((row) => pathFor(row) === selected);
    if (item) await renderDetail(item);
  } catch (error) {
    el("status").textContent = error.message;
  }
}

el("sync").addEventListener("click", async () => {
  el("sync").disabled = true;
  try {
    await action("/api/sync");
    await refresh();
  } catch (error) {
    el("status").textContent = error.message;
    el("sync").disabled = false;
  }
});

el("notes-form").addEventListener("submit", async (event) => {
  event.preventDefault();
  const current = selected;
  if (!current || el("notes-text").disabled) return;
  try {
    await action(`${current}/notes`, {notes: el("notes-text").value});
    if (selected === current) el("notes-status").textContent = "Saved";
  } catch (error) {
    if (selected === current) el("notes-status").textContent = error.message;
  }
});

el("ask-form").addEventListener("submit", async (event) => {
  event.preventDefault();
  const current = selected;
  if (!current) return;
  const button = event.submitter;
  button.disabled = true;
  el("answer").textContent = "Checking the transcript…";
  try {
    const response = await action(`${current}/ask`, {question: el("question").value});
    const result = await response.json();
    if (selected === current) el("answer").textContent = result.answer;
  } catch (error) {
    if (selected === current) el("answer").textContent = error.message;
  } finally {
    button.disabled = false;
  }
});

function sendFile(file, prefix) {
  return new Promise((resolve, reject) => {
    const xhr = new XMLHttpRequest();
    xhr.open("POST", "/api/import");
    xhr.responseType = "json";
    xhr.setRequestHeader("X-Pocket-Action", "1");
    xhr.setRequestHeader("X-Audio-Name", encodeURIComponent(file.name));
    xhr.upload.onprogress = (event) => {
      if (event.lengthComputable) {
        el("upload").textContent = `${prefix} ${Math.round(event.loaded * 100 / event.total)}%`;
      }
    };
    xhr.onload = () => {
      if (xhr.status >= 200 && xhr.status < 300) resolve();
      else reject(new Error(xhr.response?.detail || `Upload failed (HTTP ${xhr.status}).`));
    };
    xhr.onerror = () => reject(new Error("Transfer interrupted. Select the file to retry."));
    xhr.send(file);
  });
}

el("files").addEventListener("change", async (event) => {
  const input = event.target;
  const files = [...input.files];
  input.disabled = true;
  el("upload").hidden = false;
  const errors = [];
  let saved = 0;
  for (const file of files) {
    const prefix = `Uploading ${file.name}…`;
    el("upload").textContent = prefix;
    try {
      await sendFile(file, prefix);
      saved++;
    } catch (error) {
      errors.push(`${file.name} — ${error.message}`);
    }
  }
  el("upload").textContent = [`${saved} of ${files.length} saved to the Mac mini.`, ...errors].join(" ");
  input.value = "";
  input.disabled = false;
  await refresh();
});

async function poll() {
  await refresh();
  setTimeout(poll, 3000);
}
poll();
