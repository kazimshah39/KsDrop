import { parseRequest, uploadFile } from './request.mjs';

const fragment = location.hash;
const request = parseRequest(fragment);
const form = document.querySelector('#upload-form');
const picker = document.querySelector('#file');
const button = document.querySelector('#upload');
const progress = document.querySelector('#progress');
const status = document.querySelector('#status');
const title = document.querySelector('#request-title');
const limit = document.querySelector('#file-limit');
const expired = 'This upload link expired. Ask for a new one.';
const results = {
  sent: 'File sent.',
  used: 'A file has already been sent with this link.',
  rejected: 'This upload link was rejected. Ask for a new one.',
  'too-large': 'The storage service rejected this file as too large. Choose a smaller file.',
  network: 'Could not connect to storage. Try again.',
  failed: 'Could not send the file. Try again.',
};

function showStatus(message, error = false) {
  status.textContent = message;
  status.toggleAttribute('data-error', error);
}

function selectedFile() {
  return picker.files.length === 1 ? picker.files[0] : null;
}

function checkFile() {
  const file = selectedFile();
  const problem = file?.size === 0 ? 'Choose a file that isn’t empty.'
    : file?.size > request.maxBytes ? 'This file is too large. Choose a smaller file.' : '';
  if (problem) picker.setAttribute('aria-invalid', 'true');
  else picker.removeAttribute('aria-invalid');
  button.disabled = !file || Boolean(problem);
  showStatus(problem, Boolean(problem));
  return button.disabled ? null : file;
}

function finish(message, error = false) {
  form.hidden = true;
  picker.value = '';
  showStatus(message, error);
}

if (request.kind === 'ready') {
  if (request.title.trim()) {
    title.textContent = request.title;
    title.hidden = false;
  }
  const bytes = new Intl.NumberFormat().format(request.maxBytes);
  limit.textContent = 'Max size: ' + bytes + (request.maxBytes === 1 ? ' byte.' : ' bytes.');
  form.hidden = false;
} else {
  showStatus(request.kind === 'expired' ? expired : 'Open a valid KsDrop upload link to send a file.', true);
}

picker.addEventListener('change', checkFile);
form.addEventListener('submit', async (event) => {
  event.preventDefault();
  if (request.kind !== 'ready' || form.hidden || picker.disabled || location.hash !== fragment) return;
  if (request.expiresAt <= Date.now() / 1000) {
    finish(expired, true);
    return;
  }
  const file = checkFile();
  if (!file) return;

  picker.disabled = true;
  button.disabled = true;
  progress.removeAttribute('value');
  progress.hidden = false;
  showStatus('Uploading…');

  const result = await uploadFile(request.url, file, ({ lengthComputable, loaded, total }) => {
    if (lengthComputable && total > 0) {
      progress.max = total;
      progress.value = loaded;
    }
  });
  progress.hidden = true;
  if (result === 'sent' || result === 'used' || result === 'rejected') {
    finish(result === 'rejected' && request.expiresAt <= Date.now() / 1000 ? expired : results[result], result === 'rejected');
  } else {
    picker.disabled = false;
    button.disabled = false;
    showStatus(results[result], true);
  }
});

// Opening another request in this tab must not use the earlier request's file or URL.
window.addEventListener('hashchange', () => location.reload());
