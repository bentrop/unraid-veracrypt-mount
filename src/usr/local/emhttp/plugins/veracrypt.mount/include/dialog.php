<?php
/*
 * The mount dialog, shared by the Volumes tab and the Dashboard tile, so there
 * is one password form to maintain and review. Markup only: js/vcmount.js
 * gives it its behaviour.
 */

// Unraid's display settings for usage bars (Settings > Display Settings), for the
// script to colour bars exactly as Unraid's usage_color() does (Helpers.php).
$vcm_display = $GLOBALS['display'] ?? [];
?>
<div id="vcm-display" hidden
     data-text="<?= (int) ($vcm_display['text'] ?? 0) ?>"
     data-warning="<?= (int) ($vcm_display['warning'] ?? 0) ?>"
     data-critical="<?= (int) ($vcm_display['critical'] ?? 0) ?>"></div>
<!-- The mount dialog. A real form with a real password field, so a password
     manager can fill it (UI-4). The hidden user name field holds the volume
     name, so the manager keeps one entry per volume. -->
<div id="vcm-modal" class="vcm-modal" role="dialog" aria-modal="true" aria-labelledby="vcm-mount-title" hidden>
  <!-- method, action and onsubmit are a fallback only (review H1): should the
       page script ever fail, a plain form would be sent as GET and put the
       password into the address. With these, it is never sent at all. -->
  <form id="vcm-mount-form" class="vcm-box" autocomplete="on" method="post" action="about:blank" onsubmit="return false">
    <h3 id="vcm-mount-title">Mount</h3>
    <p id="vcm-format-intro" class="vcm-format-intro" hidden>This volume has no file system yet, so it cannot be mounted.
       It can be formatted now. It is locked again, so enter the password once more.</p>
    <input type="text" id="vcm-user" name="username" autocomplete="username" class="vcm-offscreen" tabindex="-1" readonly>
    <!-- Labels beside the fields; rows are display:contents, so hiding a row
         hides its label and field together. -->
    <div class="vcm-grid">
      <div id="vcm-once-fields" class="vcm-row" hidden>
        <!-- VOL-5 leaves no trace, so the browser must not remember these either.
             The file picker puts its folder tree right after the field, so the
             field is not inside its label. -->
        <label for="vcm-file">Volume file</label>
        <div><input type="text" id="vcm-file" placeholder="/mnt/user/..." spellcheck="false" autocomplete="off"
                    data-pickroot="/mnt/" data-pickcloseonfile="true"></div>
        <label for="vcm-name">Name</label>
        <div><input type="text" id="vcm-name" maxlength="32" placeholder="letters, digits, - and _" spellcheck="false" autocomplete="off"></div>
      </div>
      <!-- Only after the engine found an unlocked volume to be empty (FS-7). The
           password was cleared by then, so it is entered again below. -->
      <div id="vcm-format-row" class="vcm-row" hidden>
        <label for="vcm-format">File system</label>
        <div><select id="vcm-format"></select></div>
      </div>
      <div id="vcm-password-label" class="vcm-row">
        <label for="vcm-password">Password</label>
        <!-- The eye is written as on Unraid's own pages (UserEdit.page). While the
             password is shown, the browser must not send it to a spelling service. -->
        <div class="vcm-password-field"><input type="password" id="vcm-password" name="password" autocomplete="current-password"
             spellcheck="false" autocapitalize="off" autocorrect="off"><i id="vcm-show-password" class="fa fa-eye" role="button"
             tabindex="-1" aria-pressed="false" aria-controls="vcm-password" title="Show password"></i></div>
      </div>
      <!-- What else unlocking needs. For "Mount a file once" each extra is
           switched on by its box; a saved volume shows only its PIM field. -->
      <div id="vcm-opts" class="vcm-opts">
        <!-- The PIM is sent with the password and goes the same way (SEC-1). -->
        <div class="vcm-opt">
          <label class="vcm-check vcm-once-only"><input type="checkbox" id="vcm-use-pim"> Use a PIM</label>
          <label for="vcm-pim" class="vcm-saved-only">PIM</label>
          <input type="password" id="vcm-pim" inputmode="numeric" maxlength="9" autocomplete="off">
        </div>
        <label class="vcm-check vcm-once-only"><input type="checkbox" id="vcm-use-keyfiles"> Use keyfiles</label>
        <div id="vcm-keyfiles-box" class="vcm-sub vcm-once-only">
          <div id="vcm-keyfiles"></div>
          <a href="#" id="vcm-keyfile-add"><i class="fa fa-fw fa-plus"></i> Add another keyfile</a>
        </div>
        <label class="vcm-check vcm-once-only"><input type="checkbox" id="vcm-read-only"> Read-only</label>
        <label class="vcm-check vcm-once-only"><input type="checkbox" id="vcm-hidden"> Open the hidden volume in this file</label>
      </div>
      <!-- A saved volume's keyfiles and hidden volume, as rows of the form. -->
      <div id="vcm-keyfile-row" class="vcm-row" hidden>
        <span class="vcm-grid-label" id="vcm-keyfile-label">Keyfile</span>
        <div id="vcm-keyfile-list" class="vcm-grid-value"></div>
      </div>
      <div id="vcm-hidden-row" class="vcm-row" hidden>
        <span class="vcm-grid-label">Opens</span>
        <div class="vcm-grid-value">the hidden volume</div>
      </div>
    </div>
    <p id="vcm-once-note" class="vcm-note">Nothing about this volume is saved or logged. If the file also holds a
       hidden volume, open the outer one read-only.</p>
    <!-- Linux cannot protect a hidden volume while its outer one is written to. -->
    <p id="vcm-hidden-warn" class="vcm-warning" hidden></p>
    <div id="vcm-format-confirm" hidden>
      <p class="vcm-warning"><b>Formatting erases everything in this volume</b><span id="vcm-format-outer">, also a hidden volume in
         the same file</span>.
         If it should contain files, click Cancel: its file system may be damaged.</p>
      <label class="vcm-check"><input type="checkbox" id="vcm-format-ok"> Erase and format this volume</label>
    </div>
    <p id="vcm-dialog-http" class="vcm-warning" hidden>This page is open over HTTP: the password crosses your network
       unencrypted.</p>
    <!-- Review P1: with "require HTTPS" on, a page opened over plain HTTP offers no
         password field at all, so the password cannot leave the browser. -->
    <p id="vcm-dialog-https" class="vcm-warning" hidden>The setting "Require HTTPS to mount" is on, but this
       page is open over HTTP. <a id="vcm-https-link" href="#">Open it over HTTPS</a>, or unlock over SSH with
       <code>vcmount</code>.</p>
    <p id="vcm-pim-warn" class="vcm-warning" hidden>This PIM is very large, so unlocking takes much longer than
       usual. It is stopped after 3 minutes. Check the PIM, or click <b id="vcm-pim-anyway">Mount anyway</b>.</p>
    <p id="vcm-mount-error" class="vcm-error" hidden></p>
    <!-- Shown while unlocking: checking a password is slow on purpose. -->
    <div id="vcm-progress" class="vcm-progress" hidden>
      <div class="vcm-progress-head"><i class="fa fa-fw fa-circle-o-notch fa-spin"></i>
        <span id="vcm-progress-text"></span><span id="vcm-progress-time" class="vcm-progress-time"></span></div>
      <div class="vcm-progress-bar"><span id="vcm-progress-fill"></span></div>
      <p id="vcm-progress-note" class="vcm-note"></p>
    </div>
    <div class="vcm-buttons">
      <input type="submit" id="vcm-mount-submit" value="Mount">
      <input type="button" id="vcm-stop-other" value="Stop the other unlock" hidden>
      <input type="button" id="vcm-skip" value="Skip" hidden>
      <input type="button" id="vcm-cancel" value="Cancel">
    </div>
  </form>
</div>
