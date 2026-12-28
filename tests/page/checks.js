// Checks of the Volumes tab, run on the page serve.py shows: runChecks() resolves to
// a list of lines, runChecks(['trim']) runs only those named.
window.runChecks = async function (only) {
  var out = [], $ = jQuery;
  var wait = ms => new Promise(r => setTimeout(r, ms));
  var until = async (f, ms) => { for (var t = 0; t < (ms || 3000); t += 50) { if (f()) return true; await wait(50); } return false; };
  var mock = d => $.post('/mock', d);
  var ok = (c, t, got) => out.push((c ? 'ok:   ' : 'FAIL: ') + t + (c || got === undefined ? '' : '  [got: ' + got + ']'));
  var swalOpen = () => $('.sweet-alert.showSweetAlert.visible, .sweet-alert.showSweetAlert').length > 0;
  var swalTitle = () => $('.sweet-alert h2').text();
  var press = c => { $('.sweet-alert button.' + c).trigger('click'); };
  var row = n => $('#vcm-rows tr[data-name="' + n + '"]');
  var reset = async () => { if (swalOpen()) { swal.close(); await wait(500); } $('#vcm-cancel').trigger('click'); $('#vcm-info-close').trigger('click'); await mock({ reset: 1 }); await closeEdit(); await wait(100); document.dispatchEvent(new Event('visibilitychange')); await wait(400); };
  var poke = async () => { document.dispatchEvent(new Event('visibilitychange')); await wait(50); await until(() => !$.active); await wait(200); };   // the page asks for the list again; on a busy computer the answer takes a while
  var change = async (name, fields) => { await mock({ change: JSON.stringify({ [name]: fields }) }); await poke(); };
  var openInfo = async n => { row(n).find('.vcm-info').first().trigger('click'); await until(() => $('#vcm-info').is(':visible')); };
  var closeInfo = async () => { $('#vcm-info-close').trigger('click'); await wait(50); };
  var openEdit = async n => { row(n).find('input.vcm-edit').trigger('click'); await until(() => $('#vcm-edit').is(':visible')); await wait(50); };
  // The first press may be "Reset", which fills the form again before the next one closes it.
  var closeEdit = async () => { for (var i = 0; i < 10 && $('#vcm-edit').is(':visible'); i++) { $('#e-done').trigger('click'); await wait(300); } };
  var savedVolume = async n => { var all = (await $.getJSON('/log')).filter(x => x.action === 'save-config'); return JSON.parse(all[all.length - 1].config).volumes.filter(v => v.name === n)[0]; };
  var T = {
    names: async () => {
      row('photos').find('i.vcm-dismount').trigger('click'); await until(swalOpen);
      ok(/Dismount Family photos\?/.test(swalTitle()), 'the confirmation uses the display name', swalTitle());
      swal.close(); await wait(500);
      await mock({ answers: JSON.stringify({ 'dismount:photos': { a: { ok: false, code: 5, error: 'busy', details: { programs: ['bash (1)'] } } } }) });
      row('photos').find('input.vcm-dismount').trigger('click'); await until(swalOpen);
      ok(/^Family photos is still in use/.test(swalTitle()), 'the "in use" dialog uses the display name', swalTitle());
      ok(document.activeElement === $('.sweet-alert button.cancel')[0], 'Cancel has the focus there');
    },
    slow: async () => {
      await mock({ busy: Date.now() / 1000 + 3, answers: JSON.stringify({ 'dismount:documents': { lock: 2, a: { ok: false, code: 1, timed_out: true, still_running: true, error: 'x' } } }) });
      row('documents').find('input.vcm-dismount').trigger('click'); await wait(1200);
      ok(!swalOpen(), 'a dismount that goes on shows no error', swalTitle());
      ok(/Dismounting/.test(row('documents').find('input').first().val()), 'its row still says "Dismounting"', row('documents').find('input').first().val());
      await until(() => row('documents').find('input.vcm-mount').length, 9000);
      ok(row('documents').find('input.vcm-mount').length === 1 && !swalOpen(), 'then it shows as locked, without a message', swalTitle());
    },
    slowfail: async () => {
      await mock({ busy: Date.now() / 1000 + 1, answers: JSON.stringify({ 'dismount:photos': { a: { ok: false, code: 1, lost: true, error: 'No answer from the server.' } } }) });
      row('photos').find('input.vcm-dismount').trigger('click'); await until(swalOpen, 9000);
      ok(/Family photos is still mounted/.test(swalTitle()), 'still mounted afterwards: says so', swalTitle());
    },
    slowforce: async () => {
      await mock({ busy: Date.now() / 1000 + 3, answers: JSON.stringify({ 'dismount:photos': { a: { ok: false, code: 5, error: 'busy' } }, 'dismount-force:photos': { lock: 1, a: { ok: false, code: 1, timed_out: true, still_running: true, error: 'x' } } }) });
      row('photos').find('input.vcm-dismount').trigger('click'); await until(swalOpen); await wait(600);
      press('confirm'); await wait(1200);
      ok(!swalOpen() && /Dismounting/.test(row('photos').find('input').first().val()), 'forced and slow: the dialog closes, the row waits');
      await until(() => row('photos').find('input.vcm-mount').length, 9000);
      ok(row('photos').find('input.vcm-mount').length === 1 && !swalOpen(), 'then it is locked');
    },
    slowall: async () => {
      await mock({ busy: Date.now() / 1000 + 1, answers: JSON.stringify({ 'dismount-all': { a: { ok: false, code: 1, timed_out: true, still_running: true, error: 'x' } } }) });
      $('#vcm-dismount-all').trigger('click'); await until(swalOpen); await wait(600); press('confirm'); await wait(900);
      ok($('#vcm-dismount-all').prop('disabled') && !swalOpen(), 'Dismount all waits too');
      await until(swalOpen, 9000);
      ok(/Documents, Family photos are still open/.test(swalTitle()) && !$('#vcm-dismount-all').prop('disabled'), 'and names what is still open', swalTitle());
    },
    mountall: async () => {
      $('#vcm-mount-all').trigger('click'); await wait(300);
      ok(/1 of 3/.test($('#vcm-mount-title').text()), 'Mount all counts: 1 of 3', $('#vcm-mount-title').text());
      $('#vcm-skip').trigger('click'); await wait(300);
      ok(/2 of 3/.test($('#vcm-mount-title').text()) && /Music/.test($('#vcm-mount-title').text()), 'after Skip: 2 of 3', $('#vcm-mount-title').text());
      await mock({ answers: JSON.stringify({ 'mount:music': { a: { ok: true, volume: { name: 'music', display_name: 'Music', state: 'mounted' }, share_error: 'The share failed.', trim_note: 'Mounted <without> TRIM.' } } }) });
      $('#vcm-password').val('x'); $('#vcm-mount-form').trigger('submit'); await until(swalOpen); await wait(300);
      ok(/The share failed\.[\s\S]*Mounted <without> TRIM\./.test($('.sweet-alert').text()), 'it says why TRIM stays off', $('.sweet-alert').text());
      ok(swalOpen() && $('#vcm-modal').prop('hidden'), 'a problem is shown alone, not over the next password dialog');
      press('confirm'); await wait(800);
      ok(!$('#vcm-modal').prop('hidden') && /3 of 3/.test($('#vcm-mount-title').text()), 'after OK the next one is asked for', $('#vcm-mount-title').text());
      $('#vcm-cancel').trigger('click'); await wait(200);
      row('music').find('input.vcm-mount').trigger('click'); await wait(300);
      ok(!/ of /.test($('#vcm-mount-title').text()), 'a single mount has no count', $('#vcm-mount-title').text());
    },
    eye: async () => {
      row('finance').find('input.vcm-mount').trigger('click'); await wait(300);
      var eye = $('#vcm-show-password'), f = $('#vcm-password');
      ok(eye.length === 1 && eye.is(':visible'), 'the password field has an eye');
      if (!eye.length) { return; }
      f.val('abc'); eye.trigger('click');
      ok(f.attr('type') === 'text' && f.val() === 'abc', 'it shows the password');
      ok(f.attr('spellcheck') === 'false' && f.attr('autocapitalize') === 'off', 'a shown password is not sent to a spelling service');
      ok(eye.attr('aria-pressed') === 'true' && /Hide/.test(eye.attr('title')), 'it now offers to hide it');
      await mock({ answers: JSON.stringify({ 'mount:finance': { wait: 1, a: { ok: false, code: 2, error: 'Wrong password.' } } }) });
      $('#vcm-pim').val('5'); $('#vcm-mount-form').trigger('submit');
      ok(f.attr('type') === 'password', 'sending hides it at once'); await wait(500);
      ok(f.attr('type') === 'password' && f.val() === '', 'and empties it');
      await wait(1200);
      eye.trigger('click'); $('#vcm-cancel').trigger('click'); await wait(100);
      ok(f.attr('type') === 'password', 'closing the dialog hides it');
      row('finance').find('input.vcm-mount').trigger('click'); await wait(300);
      ok(f.attr('type') === 'password' && eye.attr('aria-pressed') === 'false', 'it opens hidden');
    },
    format: async () => {
      var sent = async () => (await $.getJSON('/log')).filter(x => /^mount/.test(x.action));
      var none = { ok: false, code: 4, error: 'This volume has no file system yet.', details: { reason: 'no_filesystem', size_bytes: 2e8,
        formats: [{ type: 'xfs', label: 'XFS', min_bytes: 314572800, fits: false }, { type: 'btrfs', label: 'Btrfs', min_bytes: 134217728, fits: true }, { type: 'ext4', label: 'ext4', min_bytes: 8388608, fits: true }] } };
      var says = a => mock({ answers: JSON.stringify(a) });
      var send = async () => { $('#vcm-mount-form').trigger('submit'); await wait(100); await until(() => !$.active && !$('#vcm-mount-submit').prop('disabled')); await wait(100); };
      var offered = () => $('#vcm-format').is(':visible') && $('#vcm-format-ok').is(':visible') && $('#vcm-mount-submit').val() === 'Format and mount';
      row('music').find('input.vcm-mount').trigger('click'); await wait(300);
      ok(!$('#vcm-format').is(':visible') && !$('#vcm-format-ok').is(':visible'), 'an ordinary mount offers no formatting');
      await says({ 'mount:music': { a: none } });
      $('#vcm-password').val('x'); await send();
      ok(offered() && !$('#vcm-mount-error').is(':visible'), 'an empty volume: the dialog offers to format it', $('#vcm-mount-submit').val());
      ok($('#vcm-format').val() === 'btrfs' && $('#vcm-format option[value=xfs]').prop('disabled') && /needs 300 MB/.test($('#vcm-format option[value=xfs]').text()), 'too small for XFS: the next one is chosen', $('#vcm-format').text());
      ok($('#vcm-password').val() === '' && !$('#vcm-format-ok').prop('checked'), 'the password is empty and the box not ticked');
      ok(document.documentElement.scrollWidth <= window.innerWidth && $('.vcm-box')[0].scrollWidth <= $('.vcm-box')[0].clientWidth + 1, 'the dialog fits');
      var before = (await sent()).length;
      $('#vcm-password').val('x'); $('#vcm-mount-form').trigger('submit'); await wait(300);
      ok((await sent()).length === before && /Tick/.test($('#vcm-mount-error').text()), 'without the tick nothing is sent', $('#vcm-mount-error').text());
      await says({ 'mount:music': { a: { ok: false, code: 2, error: 'Could not unlock: wrong password.' } } });
      $('#vcm-format').val('ext4'); $('#vcm-format-ok').prop('checked', true); $('#vcm-password').val('y'); await send();
      ok((await sent()).pop().format === 'ext4', 'the choice is sent');
      ok(offered() && /wrong password/.test($('#vcm-mount-error').text()), 'a wrong password: try again, the offer stays');
      await says({ 'mount:music': { a: { ok: false, code: 4, error: 'It is not empty.', details: { reason: 'not_empty' } } } });
      $('#vcm-password').val('x'); await send();
      ok(!$('#vcm-format').is(':visible') && $('#vcm-mount-submit').val() === 'Mount' && /not empty/.test($('#vcm-mount-error').text()), 'not empty after all: the offer goes');
      $('#vcm-cancel').trigger('click'); await wait(100);
      // Cancel, and another volume: nothing of it is left.
      await says({ 'mount:music': { a: none } });
      row('music').find('input.vcm-mount').trigger('click'); await wait(300); $('#vcm-password').val('x'); await send();
      $('#vcm-cancel').trigger('click'); await wait(100); await says({});
      row('videos').find('input.vcm-mount').trigger('click'); await wait(300);
      ok(!$('#vcm-format').is(':visible') && $('#vcm-mount-submit').val() === 'Mount', 'the next volume starts afresh');
      $('#vcm-password').val('x'); $('#vcm-mount-form').trigger('submit'); await until(() => $('#vcm-modal').prop('hidden'));
      ok((await sent()).pop().format === undefined, 'and is not formatted');
      // A file mounted once: what was chosen cannot be changed any more.
      await says({ 'mount-once': { a: none } });
      $('#vcm-once').trigger('click'); await wait(300);
      $('#vcm-file').val('/mnt/user/vault/new.hc'); $('#vcm-name').val('new'); $('#vcm-password').val('x'); await send();
      ok(offered() && $('#vcm-file').prop('disabled') && $('#vcm-hidden').prop('disabled') && $('#vcm-file').val() === '/mnt/user/vault/new.hc', 'mounted once: the file stays and is fixed');
      $('#vcm-cancel').trigger('click'); await wait(100); $('#vcm-once').trigger('click'); await wait(300);
      ok(!$('#vcm-file').prop('disabled') && $('#vcm-file').val() === '', 'opened again: it can be chosen');
      // Its keyfiles are fixed, too (audit 2026-12-28b L2).
      var links = () => $('#vcm-keyfiles .vcm-keyfile-remove:visible').length + ' ' + $('#vcm-keyfile-add').is(':visible');
      $('#vcm-file').val('/mnt/user/vault/new.hc'); $('#vcm-name').val('new'); $('#vcm-password').val('x');
      $('#vcm-use-keyfiles').prop('checked', true).trigger('change'); await wait(50);
      $('#vcm-keyfiles .e-keyfile').first().val('/mnt/user/vault/k0'); $('#vcm-keyfile-add').trigger('click');
      $('#vcm-keyfiles .e-keyfile').last().val('/mnt/user/vault/k1');
      ok(links() === '2 true', 'two keyfiles can be removed and more added', links());
      await send();
      ok(offered() && links() === '0 false' && $('#vcm-keyfiles .e-keyfile:disabled').length === 2, 'while formatting is offered, they cannot', links());
      await says({ 'mount-once': { a: { ok: false, code: 4, error: 'It is not empty.', details: { reason: 'not_empty' } } } });
      $('#vcm-format-ok').prop('checked', true); $('#vcm-password').val('x'); await send();
      ok(links() === '2 true' && !$('#vcm-keyfiles .e-keyfile:disabled').length, 'the offer is gone: they can again', links());
      $('#vcm-cancel').trigger('click'); await wait(100);
    },
    // The button and the texts say "Format" as long as that is what happens (audit 2026-12-28b L1).
    formatwords: async () => {
      var none = { ok: false, code: 4, error: 'x', details: { reason: 'no_filesystem', size_bytes: 4e8, formats: [{ type: 'xfs', label: 'XFS', min_bytes: 314572800, fits: true }] } };
      var button = () => $('#vcm-mount-submit').val();
      var submit = pim => { $('#vcm-password').val('x'); $('#vcm-pim').val(pim); $('#vcm-mount-form').trigger('submit'); };
      var warns = b => $('#vcm-pim-warn').is(':visible') && button() === b && $('#vcm-pim-warn').text().indexOf('click ' + b + '.') > 0;
      var said = async re => { await until(() => re.test($('#vcm-mount-error').text()), 8000); return re.test($('#vcm-mount-error').text()); };
      row('finance').find('input.vcm-mount').trigger('click'); await wait(300);
      submit('739184'); await wait(100);
      ok(warns('Mount anyway'), 'a very large PIM: "Mount anyway"', button());
      $('#vcm-pim').val('739').trigger('input');
      ok(button() === 'Mount', 'corrected: "Mount"', button());
      await mock({ answers: JSON.stringify({ 'mount:finance': { a: none } }) });
      submit('5'); await until(() => $('#vcm-format').is(':visible')); await wait(100);
      $('#vcm-format-ok').prop('checked', true); submit('739184'); await wait(100);
      ok(warns('Format and mount anyway'), 'the same with formatting: "Format and mount anyway"', button());
      ok($('.vcm-box')[0].scrollWidth <= $('.vcm-box')[0].clientWidth + 1, 'the dialog fits');
      $('#vcm-pim').val('739').trigger('input');
      ok(button() === 'Format and mount', 'corrected: "Format and mount"', button());
      await mock({ busy: Date.now() / 1000 + 1.5, answers: JSON.stringify({ 'mount:finance': { a: { ok: false, code: 6, error: 'busy' } } }) });
      submit('5');
      ok(await said(/has finished\. Enter the password and click Format and mount\./), 'after another action: the same button is named', $('#vcm-mount-error').text());
      $('#vcm-stop-other').trigger('click');
      ok(await said(/was stopped\. Enter the password and click Format and mount\./), 'after stopping another unlock, too', $('#vcm-mount-error').text());
      $('#vcm-cancel').trigger('click'); await wait(100);
      row('finance').find('input.vcm-mount').trigger('click'); await wait(300); submit('739184'); await wait(100);
      ok(warns('Mount anyway'), 'the next mount says "Mount anyway" again', button());
      $('#vcm-cancel').trigger('click'); await wait(100);
      // Mount all: Skip during the offer.
      $('#vcm-mount-all').trigger('click'); await wait(300);
      var first = $('#vcm-mount-title').text();
      await mock({ answers: JSON.stringify({ mount: { a: none } }) });
      submit('5'); await until(() => $('#vcm-format').is(':visible')); await wait(100);
      ok($('#vcm-format').is(':visible'), 'Mount all: formatting is offered', $('#vcm-mount-error').text());
      $('#vcm-format-ok').prop('checked', true); $('#vcm-skip').trigger('click'); await wait(300);
      ok($('#vcm-mount-title').text() !== first && !$('#vcm-format').is(':visible') && !$('#vcm-format-ok').prop('checked') && button() === 'Mount', 'after Skip nothing of it is left', button());
      $('#vcm-cancel').trigger('click'); await wait(100);
    },
    editnote: async () => {
      row('finance').find('input.vcm-edit').trigger('click'); await wait(500);
      ok(!$('#e-mounted-note').is(':visible') && !/For a mounted volume/.test($('#vcm-edit').find('p:visible').text()), 'locked volume: no note about mounted ones');
      $('#e-done').trigger('click'); await wait(300);
      row('photos').find('input.vcm-edit').trigger('click'); await wait(500);
      ok(/idle lock/.test($('#vcm-edit > form > p.vcm-note:visible').text()), 'mounted volume: the note is there');
      ok($('#e-dep-add').prop('disabled'), 'every container is a dependent already: "Add" cannot be pressed');
      $('#e-deps .vcm-dep-remove').first().trigger('click');
      ok(!$('#e-dep-add').prop('disabled'), 'one removed: it can'); $('#e-done').trigger('click'); await wait(500);
      $('#e-done').trigger('click'); await wait(300);
    },
    trimedit: async () => {
      await openEdit('music');
      var box = $('#e-trim'), warn = 'Switch on TRIM?';
      ok(/Not for FAT32 or NTFS\./.test(box.closest('label').text().replace(/\s+/g, ' ')), 'the TRIM setting says for which volumes it is not');
      var why = b => $(b).closest('label').find('.vcm-why:visible').text();
      ok(box.length === 1 && !box.prop('checked') && !box.prop('disabled'), 'Edit has the TRIM box, off');
      if (!box.length) { return; }
      box.trigger('click'); await until(swalOpen);
      ok(swalTitle() === warn, 'ticking it asks about a hidden volume', swalTitle());
      await wait(700);
      ok(document.activeElement === $('.sweet-alert button.cancel')[0], 'Cancel has the focus');
      press('cancel'); await wait(500);
      ok(!box.prop('checked') && $('#e-apply').prop('disabled'), 'Cancel leaves it unticked, with nothing to save');
      box.trigger('click'); await until(swalOpen); await wait(600);
      ok($('.sweet-alert button.confirm').text().trim() === 'Switch on', 'the button says "Switch on"', $('.sweet-alert button.confirm').text());
      press('confirm'); await wait(500);
      ok(box.prop('checked') && !$('#e-apply').prop('disabled'), '"Switch on" ticks it, and it can be saved');
      ok(/gives space back/.test($('#s-unlock').text()), 'the summary says so', $('#s-unlock').text());
      ok($('#e-hidden').prop('disabled') && $('#e-ro').prop('disabled'), 'then neither "hidden volume" nor "read-only" can be ticked');
      ok(why('#e-hidden') === 'Not possible together with TRIM.' && why('#e-ro') === why('#e-hidden') && why('#e-trim') === '', 'and both say why, in the open', why('#e-hidden'));
      $('#e-apply').trigger('click'); await wait(400);
      ok((await savedVolume('music')).trim === true, 'saving sends trim: true');
      box.trigger('click'); await wait(100);
      ok(!swalOpen() && !box.prop('checked') && !$('#e-hidden').prop('disabled') && !$('#e-ro').prop('disabled'), 'switching it off asks nothing and frees the other two');
      ['#e-hidden', '#e-ro'].forEach(function (other) {
        $(other).trigger('click');
        ok(box.prop('disabled') && !box.prop('checked') && why('#e-trim') === 'Not possible with a hidden or read-only volume.', other + ' ticked: TRIM cannot be, and says why', why('#e-trim'));
        $(other).trigger('click');
        ok(!box.prop('disabled'), other + ' unticked: it can again');
      });
      $('#e-apply').trigger('click'); await wait(400);
      ok((await savedVolume('music')).trim === undefined, 'off: trim is not sent');
      await closeEdit(); await openEdit('photos');
      ok(box.prop('checked') && $('#f-mount').prop('open'), 'a volume with TRIM opens with it ticked and in view');
      $('#e-display').val('Photos').trigger('input'); $('#e-apply').trigger('click'); await wait(400);
      ok((await savedVolume('photos')).trim === true, 'saving something else keeps it');
      await closeEdit();
      // Only possible in a settings file changed by hand; neither may get stuck.
      await change('finance', { trim: true, read_only: true }); await openEdit('finance');
      ok(!box.prop('disabled') && !$('#e-ro').prop('disabled'), 'both ticked in the file: both can be unticked');
      await closeEdit();
    },
    // The answer about a hidden volume belongs to one file.
    trimfile: async () => {
      var warn = 'Switch on TRIM?', box = $('#e-trim');
      var saves = async () => (await $.getJSON('/log')).filter(x => x.action === 'save-config').length;
      var file = f => $('#e-file').val(f).trigger('input');
      await openEdit('photos');
      $('#e-display').val('Photos').trigger('input'); $('#e-apply').trigger('click'); await wait(400);
      ok(!swalOpen() && await saves() === 1, 'the same file: saved without asking');
      file('/mnt/user/vault/other.hc'); $('#e-apply').trigger('click'); await wait(700);
      ok(swalOpen() && swalTitle() === warn && await saves() === 1, 'another file: asks before saving', swalTitle());
      if (!swalOpen()) { await closeEdit(); return; }
      ok(document.activeElement === $('.sweet-alert button.cancel')[0], 'Cancel has the focus');
      press('cancel'); await wait(500);
      ok(await saves() === 1 && $('#vcm-edit').is(':visible') && !box.prop('checked') && !$('#e-hidden').prop('disabled'), 'Cancel saves nothing; the window stays, TRIM unticked');
      ok($('#e-file').val() === '/mnt/user/vault/other.hc' && !$('#e-apply').prop('disabled'), 'the other changes are still there');
      box.trigger('click'); await until(swalOpen); await wait(600); press('confirm'); await wait(500);
      $('#e-apply').trigger('click'); await wait(500);
      ok(!swalOpen() && await saves() === 2, 'answered for this file: not asked twice');
      file('/mnt/user/vault/third.hc'); $('#e-apply').trigger('click'); await wait(700); press('confirm'); await wait(700);
      var v = await savedVolume('photos');
      ok(await saves() === 3 && v.file === '/mnt/user/vault/third.hc' && v.trim === true, '"Switch on" goes on with the save', JSON.stringify(v));
      file('/mnt/user/vault/third.hc '); $('#e-apply').trigger('click'); await wait(500);
      ok(!swalOpen() && await saves() === 4, 'a space at the end is no other file');
      await closeEdit();
      $('#vcm-add').trigger('click'); await until(() => $('#vcm-edit').is(':visible')); await wait(100);
      box.trigger('click'); await until(swalOpen); await wait(600); press('confirm'); await wait(500);
      file('/mnt/user/vault/new.hc'); $('#e-add').trigger('click'); await wait(700);
      ok(swalOpen() && await saves() === 4, 'a new volume, TRIM ticked before the file: asks');
      press('confirm'); await wait(900);
      ok(await saves() === 5 && (await savedVolume('new')).trim === true && !$('#vcm-edit').is(':visible'), 'then it is added');
    },
    // The outer volume can be written to while a saved volume opens the hidden one in it.
    hiddenwarn: async () => {
      var text = s => $(s + ':visible').text();
      await change('finance', { hidden: true, file: '/mnt/disk1/vault/Music.hc' });
      await openEdit('music');
      ok(/"Finance"/.test(text('#e-hidden-warn')), 'Edit warns, with the name', text('#e-hidden-warn'));
      ok($('#f-mount').prop('open'), 'its section is open');
      $('#e-ro').trigger('click');
      ok(!text('#e-hidden-warn'), 'read-only: no warning');
      $('#e-ro').trigger('click'); $('#e-file').val('/mnt/user/vault/else.hc').trigger('input');
      ok(!text('#e-hidden-warn'), 'nor for another file');
      var section = $('#f-mount');
      section.prop('open', false); $('#e-file').val('/mnt/user/vault/Music.hc').trigger('input');
      ok(section.prop('open') && /"Finance"/.test(text('#e-hidden-warn')), 'that file again, by hand: the closed section opens for the warning');
      section.prop('open', false); $('#e-file').trigger('input');
      ok(!section.prop('open'), 'only once: it can be closed');
      await closeEdit(); $('#vcm-add').trigger('click'); await until(() => $('#vcm-edit').is(':visible')); await wait(100);
      $('#e-file').val('/mnt/user/vault/Music.hc').trigger('input');
      ok(section.prop('open') && /"Finance"/.test(text('#e-hidden-warn')), 'a new volume with that file: the same');
      await closeEdit(); await openEdit('finance');
      ok(!text('#e-hidden-warn'), 'nor for the hidden volume itself');
      await closeEdit();
      row('music').find('input.vcm-mount').trigger('click'); await wait(300);
      ok(/"Finance"/.test(text('#vcm-hidden-warn')), 'the mount dialog warns', text('#vcm-hidden-warn'));
      ok(!$('#vcm-mount-submit').prop('disabled'), 'but does not forbid it');
      $('#vcm-cancel').trigger('click');
      row('finance').find('input.vcm-mount').trigger('click'); await wait(300);
      ok(!text('#vcm-hidden-warn') && /hidden volume/.test(text('#vcm-hidden-row .vcm-grid-value')), 'the hidden one: no warning, and the dialog says what it opens', text('#vcm-hidden-row .vcm-grid-value'));
      $('#vcm-cancel').trigger('click');
      await change('music', { read_only: true });
      row('music').find('input.vcm-mount').trigger('click'); await wait(300);
      ok(!text('#vcm-hidden-warn'), 'saved as read-only: no warning');
      $('#vcm-cancel').trigger('click');
      $('#vcm-once').trigger('click'); await wait(300);
      ok(!text('#vcm-hidden-warn'), 'once: none before a file is chosen');
      $('#vcm-file').val('/mnt/user/vault/Music.hc').trigger('input');
      ok(/"Finance"/.test(text('#vcm-hidden-warn')), 'then it warns');
      $('#vcm-read-only').trigger('click');
      ok(!text('#vcm-hidden-warn'), 'not when read-only is ticked');
      $('#vcm-read-only').trigger('click'); $('#vcm-hidden').trigger('click');
      ok(!text('#vcm-hidden-warn'), 'nor when the hidden one is opened');
      $('#vcm-cancel').trigger('click');
    },
    // TRIM and a hidden volume of the same file, in two saved volumes.
    trimtwin: async () => {
      var box = $('#e-trim'), error = () => $('#vcm-edit-error:visible').text();
      var saves = async () => (await $.getJSON('/log')).filter(x => x.action === 'save-config').length;
      var why = (outer, inner) => '"' + outer + '" has TRIM and "' + inner + '" opens the hidden volume in the same file: trimming would destroy the hidden volume. Switch TRIM off for "' + outer + '".';
      await change('finance', { hidden: true, file: '/mnt/disk1/vault/Music.hc' }); await openEdit('music');
      box.trigger('click'); await wait(700);
      ok(!swalOpen() && !box.prop('checked') && error() === why('Music', 'Finance'), 'ticking TRIM: refused without a question, with both names', error());
      ok($('#e-apply').prop('disabled'), 'nothing to save');
      $('#e-file').val('/mnt/user/vault/else.hc').trigger('input');
      box.trigger('click'); await until(swalOpen); await wait(600); press('confirm'); await wait(500);
      ok(box.prop('checked'), 'another file: possible');
      $('#e-file').val('/mnt/user0/vault/Music.hc').trigger('input'); $('#e-apply').trigger('click'); await wait(700);
      ok(!swalOpen() && error() === why('Music', 'Finance') && await saves() === 0, 'back to that file: refused, not asked, nothing sent', error());
      $('#e-file').val('/mnt/disk2/vault/Music.hc').trigger('input'); $('#e-apply').trigger('click'); await until(swalOpen); await wait(600);
      ok(swalOpen(), 'the same path on another disk is another file: asked as usual');
      press('cancel'); await wait(500); await closeEdit();
      await openEdit('videos');
      $('#e-file').val('/mnt/cache/vault/Family photos.hc').trigger('input'); $('#e-hidden').trigger('click');
      $('#e-apply').trigger('click'); await wait(500);
      ok(error() === why('Family photos', 'Videos') && await saves() === 0, 'the hidden volume added second: refused as well', error());
      $('#e-hidden').trigger('click'); $('#e-apply').trigger('click'); await wait(500);
      ok(await saves() === 1, 'without it, it is saved');
      await closeEdit();
    },
    // The form is filled again by Reset while the question is on screen.
    trimrace: async () => {
      var box = $('#e-trim');
      var saved = await $.post('/plugins/veracrypt.mount/include/action.php', { action: 'config' });
      saved.volumes.forEach(function (v) { if (v.name === 'music') { v.hidden = true; } });
      await openEdit('music');
      await mock({ answers: JSON.stringify({ config: { wait: 1.5, a: saved } }) });
      $('#e-display').val('x').trigger('input'); $('#e-done').trigger('click');   // Reset
      box.trigger('click'); await until(swalOpen); await until(() => $('#e-hidden').prop('checked')); await wait(600);
      press('confirm'); await wait(500);
      ok($('#e-hidden').prop('checked') && !box.prop('checked'), 'a hidden volume ticked meanwhile: TRIM stays off');
      $('#e-hidden').trigger('click');
      box.trigger('click'); await until(swalOpen); $('#e-done').trigger('click'); await wait(600);
      press('confirm'); await wait(100);
      ok(!box.prop('checked'), 'Reset pressed meanwhile: the answer no longer counts');
      await wait(1800); await mock({ answers: '{}' });
      box.prop('checked', true); $('#e-hidden').prop('checked', true);
      $('#e-display').val('x').trigger('input'); $('#e-apply').trigger('click'); await wait(700);
      ok(!swalOpen() && /hidden volume.*TRIM.*destroy/.test($('#vcm-edit-error').text()), 'both at once are refused', $('#vcm-edit-error').text());
      ok(!(await $.getJSON('/log')).some(x => x.action === 'save-config'), 'and nothing is sent');
      await closeEdit(); await openEdit('photos');
      await mock({ answers: JSON.stringify({ config: { wait: 1.5, a: saved } }) });
      $('#e-file').val('/mnt/user/vault/other.hc').trigger('input'); $('#e-done').trigger('click');   // Reset
      $('#e-apply').trigger('click'); await until(swalOpen);
      await until(() => $('#e-file').val() !== '/mnt/user/vault/other.hc'); await wait(600);
      press('cancel'); await wait(500); await mock({ answers: '{}' });
      ok(!box.prop('checked') && !$('#e-apply').prop('disabled'), 'filled again, then Cancel: TRIM is off, and that can be saved');
      await closeEdit();
    },
    trimusage: async () => {
      var usage = n => row(n).children().eq(3).find('.vcm-l2').text();
      ok(usage('photos') === '57 MB free of 105 MB · btrfs · 48 MB on disk', 'Usage says what is on the disk', usage('photos'));
      ok(usage('documents') === '4 MB free of 105 MB · ntfs', 'without TRIM as before', usage('documents'));
      var height = row('photos').height();
      await change('photos', { trim_state: 'working', trim_percent: 40 });
      ok(/ · freeing space…$/.test(usage('photos')), 'at work: "freeing space…"', usage('photos'));
      ok(row('photos').height() === height, 'the row keeps its height', height + ' -> ' + row('photos').height());
      await change('photos', { trim_state: 'on', low_disk: true, can_grow_bytes: 40e9 });
      ok(/can still grow by 40\.0 GB/.test(row('photos').find('.fa-warning').attr('title')), 'a full disk is marked in the row');
      await change('documents', { low_disk: true, can_grow_bytes: 40e9 });
      ok(row('documents').find('.fa-warning').length === 1, 'also without TRIM');
    },
    triminfo: async () => {
      var text = l => $('#vcm-info dt').filter(function () { return $(this).text() === l; }).next('dd').text();
      var button = () => $('#vcm-info .vcm-trim-now');
      await openInfo('documents');
      ok(text('TRIM') === '' && text('On disk') === '' && !button().length, 'without TRIM the window is as before');
      await closeInfo(); await openInfo('photos');
      ok(text('On disk') === '48 MB of 105 MB, about 30 MB can be freed', 'it says what can be freed', text('On disk'));
      ok(button().text() === 'Free space now', 'and offers it', button().text());
      var texts = { next_mount: 'Starts with the next mount.', hidden: 'Off: the file may hold a hidden volume.', no_answer: 'Off until the next mount: a disk did not answer in time.', disk: 'The disk\'s file system cannot give space back.',
        filesystem: 'Not possible with this volume\'s file system.',
        parity: 'Waits for the parity check to finish.', read_only: 'Not possible while the volume is read-only.' };
      for (var s of Object.keys(texts)) {
        await change('photos', { trim_state: s });
        ok(text('TRIM') === texts[s] && !button().length, s + ': its text, no button', text('TRIM'));
        if (/hidden|disk|filesystem|read_only/.test(s)) { ok(!/can be freed/.test(text('On disk')), s + ': and no promise', text('On disk')); }
      }
      await change('photos', { trim_state: 'working', trim_percent: 40 });
      ok(text('TRIM') === 'Freeing space… 40 %' && !button().length, 'at work: how far it is', text('TRIM'));
      await change('photos', { trim_percent: null });
      ok(text('TRIM') === 'Freeing space…', 'or only that it works', text('TRIM'));
      var today = new Date(); today.setHours(14, 2, 0, 0);
      await change('photos', { trim_state: 'on', freeable_bytes: 999999, trim_last: { at: today / 1000, freed: 30e6 } });
      ok(/^Freed 30 MB today at (14:02|0?2:02.PM)$/.test(text('TRIM')) && !button().length, 'the last result; no button below 1 MB', text('TRIM'));
      ok(text('On disk') === '48 MB of 105 MB', 'nor a promise', text('On disk'));
      await change('photos', { trim_last: { at: 1764583320, freed: 30e6 } });
      ok(/^Freed 30 MB on .*2025.* at /.test(text('TRIM')), 'an older one with its date', text('TRIM'));
      await change('photos', { low_disk: true, can_grow_bytes: 40e9 });
      ok($('#vcm-info .vcm-warning').text() === 'The disk is nearly full, and this volume can still grow by 40.0 GB. If the disk fills up, what you write to this volume can be lost. Make room on the disk.', 'a full disk: the warning is there', $('#vcm-info .vcm-warning').text());
      await change('photos', { low_disk: false });
      ok(!$('#vcm-info .vcm-warning:visible').length, 'and goes away');
      await closeInfo();
    },
    trimpress: async () => {
      var line = () => $('#vcm-info dt').filter(function () { return $(this).text() === 'TRIM'; }).next('dd').text();
      var sent = async () => (await $.getJSON('/log')).filter(x => x.action === 'trim').length;
      var press1 = () => { var b = $('#vcm-info .vcm-trim-now'); b.trigger('click'); b.trigger('click'); };
      await openInfo('photos'); $('#vcm-info .vcm-trim-now').trigger('focus');
      press1(); await wait(400);
      ok(await sent() === 1, 'two quick clicks send it once', await sent());
      ok(/^Freeing space…/.test(line()), 'the window shows the work at once', line());
      ok($('#vcm-info')[0].contains(document.activeElement), 'the focus stays in the window');
      await until(() => /^Freed 30 MB today/.test(line()), 16000);
      ok(/^Freed 30 MB today/.test(line()), 'and then the result, without another click', line());
      await closeInfo();
      // Over before the list is asked for: the text must not stay.
      await mock({ reset: 1, answers: JSON.stringify({ trim: { a: { ok: true, code: 0, message: 'started' } } }) }); await poke();
      await openInfo('photos'); press1(); await wait(300);
      ok(/^Freeing space…/.test(line()), 'a very short one is shown too', line());
      await wait(2500); ok(/^Freeing/.test(line()), 'it waits for the work to begin', line());
      await until(() => !/^Freeing/.test(line()), 6500);
      ok(/Free space now/.test(line()), 'and does not get stuck', line());
      await mock({ answers: JSON.stringify({ trim: { a: { ok: false, code: 3, error: 'A parity check is running. Try again when it has finished.', details: { reason: 'parity' } } } }) });
      press1(); await until(swalOpen);
      ok(/parity check is running/.test($('.sweet-alert').text()) && !/^Freeing/.test(line()), 'a refusal is shown', $('.sweet-alert p').text());
      swal.close(); await wait(500);
      await mock({ answers: JSON.stringify({ trim: { a: { ok: true, code: 0, done: true, freed_bytes: 0, message: 'There is nothing worth freeing on "photos".' } } }) });
      press1(); await until(swalOpen);
      ok(/nothing worth freeing/.test($('.sweet-alert').text()) && !/^Freeing/.test(line()), 'and so is "nothing to free"', $('.sweet-alert p').text());
      swal.close(); await wait(500); await closeInfo();
    },
    trimgone: async () => {
      var line = () => $('#vcm-info dt').filter(function () { return $(this).text() === 'TRIM'; }).next('dd').text();
      var started = { trim: { a: { ok: true, code: 0, message: 'started' } } };
      var press1 = () => $('#vcm-info .vcm-trim-now').trigger('click');
      await mock({ answers: JSON.stringify(started) }); await openInfo('photos');
      // The copy in the background gets the lock only after some seconds.
      var seen = [], look = setInterval(() => seen.push(line()), 50);
      press1(); await wait(3500); await mock({ change: JSON.stringify({ photos: { trim_state: 'working', trim_percent: 40 } }) });
      await until(() => /40 %/.test(line()), 6000); clearInterval(look);
      ok(/40 %/.test(line()) && !seen.some(x => /Free space now/.test(x)), 'begins late: the button does not come back in between', line());
      await change('photos', { state: 'locked', mounted_at: null, trim_state: 'on', trim_percent: null, on_disk_bytes: null, can_grow_bytes: null, freeable_bytes: null });
      ok(line() === 'on' && !$('#vcm-info .vcm-trim-now').length, 'locked meanwhile: no work, no button', line());
      await closeInfo(); await mock({ reset: 1, answers: JSON.stringify(started) }); await poke();
      await openInfo('photos'); press1(); await wait(300);
      await change('photos', { state: 'locked', mounted_at: null, on_disk_bytes: null, can_grow_bytes: null, freeable_bytes: null });
      ok(line() === 'on', 'locked before it began: the same', line());
      await closeInfo(); await mock({ reset: 1 }); await change('photos', { trim_state: 'working', trim_percent: 40, low_disk: true });
      await openInfo('photos');
      var all = (await $.post('/plugins/veracrypt.mount/include/action.php', { action: 'list' })).volumes;
      await mock({ volumes: JSON.stringify(all.filter(v => v.name !== 'photos')) }); await poke();
      ok($('#vcm-info').is(':visible') && line() === '' && !$('#vcm-info .vcm-warning:visible').length, 'removed from the list: neither progress nor warning stays', line());
      await closeInfo();
      // The list fails while a volume is shown as being freed.
      await mock({ reset: 1, answers: JSON.stringify(started) }); await poke(); await openInfo('photos'); press1(); await wait(300);
      await mock({ answers: JSON.stringify({ list: { a: { ok: false, error: 'pretend error' } } }) }); await wait(8500);
      ok(/pretend error/.test($('#vcm-rows').text()), 'an error in place of the list stays', $('#vcm-rows').text().slice(0, 60));
      ok(!/^Freeing/.test(line()), 'and the work does not stay for ever', line());
      await closeInfo(); await mock({ reset: 1, answers: JSON.stringify({ trim: { a: { ok: false, code: 6, error: 'Another action is still running.' } } }) }); await poke();
      ok(row('photos').length === 1, 'the list comes back');
      await openInfo('photos'); press1(); await until(swalOpen);
      ok(/still running/.test($('.sweet-alert p').text()) && /Free space now/.test(line()), 'another action runs: says so, the button is back', line());
      swal.close(); await wait(500);
      await mock({ answers: JSON.stringify({ trim: { http: 500, a: {} } }), change: JSON.stringify({ photos: { trim_state: 'working', trim_percent: 40 } }) });
      press1(); await until(swalOpen); await wait(300);
      ok(swalTitle() === 'No answer from the server' && /40 %/.test(line()), 'the answer is lost: the list tells whether it works', swalTitle() + ' / ' + line());
      swal.close(); await wait(500); await closeInfo();
    },
    // How it fits: meant for every width and both themes (run.html).
    layout: async () => {
      var wide = () => document.documentElement.scrollWidth <= window.innerWidth;
      var fits = s => $(s).toArray().every(e => e.scrollWidth <= e.clientWidth + 1);
      await change('photos', { file: '/mnt/user/vault/a-folder-with-a-rather-long-name/another-folder/Family photos of many years.hc', low_disk: true, can_grow_bytes: 40e9, trim_last: { at: 1764583320, freed: 30e6 } });
      ok(wide(), 'the list does not scroll sideways', document.documentElement.scrollWidth + ' > ' + window.innerWidth);
      ok(fits(row('photos').children().eq(3).find('.vcm-l2, .vcm-facts > span')), 'the Usage text is not cut off');
      await openInfo('photos');
      ok(getComputedStyle($('#vcm-info-low')[0]).textAlign !== 'justify', 'the warning there is not stretched');
      ok(fits('#vcm-info .vcm-info-box, #vcm-info dd') && wide(), 'the information window does not scroll sideways');
      await closeInfo(); await openEdit('photos');
      ok(wide() && fits('#f-mount, #f-mount dd'), 'Edit does not scroll sideways');
      await closeEdit();
    },
    order: async () => {
      await mock({ answers: JSON.stringify({ config: { a: { ok: false, code: 1, error: 'broken' } } }) });
      $.removeCookie('vcm_lockbutton');
      if (!window.LockButton) { ok(false, 'LockButton is there'); return; }
      LockButton(); var b = $('#vcm-rows');
      b.find('tr').first().insertAfter(b.find('tr').last());
      b.sortable('option', 'update').call(b[0]); await wait(900);
      ok(b.find('tr').first().attr('data-name') === 'documents', 'a refused new order is taken back on screen', b.find('tr').first().attr('data-name'));
      LockButton();
    },
    stale: async () => {
      // An old list answer that arrives late must not overwrite a newer one.
      await mock({ answers: JSON.stringify({ list: { wait: 1.2, a: { ok: true, volumes: [], settings: { require_https: false } } } }) });
      document.dispatchEvent(new Event('visibilitychange')); await wait(200);
      await mock({ answers: '{}' });
      document.dispatchEvent(new Event('visibilitychange')); await wait(1700);
      ok(row('documents').length === 1, 'a late, older list does not replace a newer one');
    },
  };
  for (var k of Object.keys(T)) {
    if (only && only.indexOf(k) < 0) { continue; }
    await reset(); out.push('--- ' + k);
    try { await T[k](); } catch (e) { out.push('FAIL: ' + k + ' threw ' + e.message); }
  }
  await reset(); return out;
};
