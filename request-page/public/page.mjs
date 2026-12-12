const fragment = location.hash;
window.addEventListener('hashchange', () => location.reload());
const form = document.querySelector('#upload-form');
const picker = document.querySelector('#file');
const button = document.querySelector('#upload');
const progress = document.querySelector('#progress');
const status = document.querySelector('#status');
const title = document.querySelector('#request-title');
const limit = document.querySelector('#file-limit');
const label = document.querySelector('label[for="file"]');
const target = document.querySelector('#request-target').dataset;
const expired = 'This upload link expired. Ask for a new one.';
const problems = {
  full: 'All file slots are used. Ask for a new link to send more.',
  rejected: 'This upload link was rejected. Ask for a new one.',
  'too-large': 'Storage rejected the file as too large. Choose a smaller file.',
  network: 'The connection dropped. Ask the requester to check what arrived before trying again.',
  failed: 'Could not send the remaining files. Try again.',
};
let pending = [];

function showStatus(message, error = false) {
  status.textContent = message;
  status.toggleAttribute('data-error', error);
}

showStatus('Loading upload link…');
loadRequest(fragment, target.account, target.bucket).then(request => {
  if (location.hash !== fragment) return;
  showStatus('');
  if (request.kind === 'ready') {
    const sender = requestSender(request);
    if (request.title.trim()) {
      title.textContent = request.title;
      title.hidden = false;
    }
    if (request.slots.length === 1) {
      label.textContent = 'Choose one file';
      picker.multiple = false;
    }
    const mb = new Intl.NumberFormat().format(request.maxBytes / 1_000_000);
    limit.textContent = `Up to ${request.slots.length} ${request.slots.length === 1 ? 'file' : 'files'}, ${mb} MB per file.`;
    form.hidden = false;

    picker.addEventListener('change', () => {
      const files = Array.from(picker.files);
      const problem = files.length > sender.remaining ? `Choose up to ${sender.remaining} ${sender.remaining === 1 ? 'file' : 'files'}.`
        : files.some(file => file.size === 0) ? 'Remove empty files before sending.'
        : files.some(file => file.size > request.maxBytes) ? `Choose files no larger than ${mb} MB each.` : '';
      pending = problem ? [] : files;
      if (problem) picker.setAttribute('aria-invalid', 'true');
      else picker.removeAttribute('aria-invalid');
      button.disabled = pending.length === 0;
      showStatus(problem, Boolean(problem));
    });

    form.addEventListener('submit', async event => {
      event.preventDefault();
      if (form.hidden || picker.disabled || pending.length === 0 || location.hash !== fragment) return;
      picker.disabled = true;
      button.disabled = true;
      progress.removeAttribute('value');
      progress.hidden = false;
      const total = pending.length;
      showStatus(total === 1 ? 'Uploading…' : `Uploading 1 of ${total}…`);
      const { sent, result } = await sender.send(pending, (done, { lengthComputable, loaded, total: bytes }) => {
        if (total > 1) showStatus(`Uploading ${done + 1} of ${total}…`);
        if (lengthComputable && bytes > 0) {
          progress.max = total;
          progress.value = done + loaded / bytes;
        }
      }, () => location.hash === fragment);
      progress.hidden = true;
      if (result === 'changed') return;

      const sentText = sent ? (sent === 1 ? 'File sent.' : `${sent} files sent.`) : '';
      const problem = result === 'expired' || (result === 'rejected' && request.expiresAt <= Date.now() / 1000)
        ? expired : problems[result];
      showStatus([sentText, problem].filter(Boolean).join(' '), Boolean(problem));
      pending = pending.slice(sent);
      if (result === 'full' || result === 'expired' || result === 'rejected' || result === 'network' || sender.remaining === 0) {
        form.hidden = true;
      } else {
        picker.disabled = false;
        button.disabled = pending.length === 0;
      }
      if (!pending.length || form.hidden) picker.value = '';
    });
  } else {
    showStatus(request.kind === 'expired' ? expired : request.kind === 'unavailable'
      ? 'Couldn’t load the request. Check your connection and reload.'
      : 'This upload link is invalid or no longer available. Ask for a new one.', true);
  }
});
