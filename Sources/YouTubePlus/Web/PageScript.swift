import Foundation

/// The JavaScript injected into youtube.com.
///
/// Two things matter here. First, skipping runs inside the page: the segment
/// list and preferences are pushed in once per video, so no message crosses into
/// Swift on the hot path. Second, the page is expensive enough at 4K that this
/// script must stay nearly free — so it is event driven. Skips ride YouTube's
/// own `timeupdate`, DOM cleanup runs from a throttled MutationObserver, and
/// nothing polls `querySelectorAll` on a timer.
enum PageScript {

    static let source = """
    (function () {
      if (window.__ytplus) { return; }

      var post = function (payload) {
        try { window.webkit.messageHandlers.ytplus.postMessage(payload); } catch (e) {}
      };

      // ---- Stop ads being scheduled at all --------------------------------
      //
      // Blocking ad requests at the network layer is not enough: the player
      // still reserves the ad slot from its player response and then sits on a
      // black screen buffering a video that will never arrive, for about as
      // long as the ad would have run. So the ad placements are removed from
      // the response before YouTube's own code ever reads them.
      //
      // Only a handful of top-level keys are touched, and the JSON hook checks
      // them with `in` rather than walking the object, so it costs nothing on
      // the thousands of unrelated parses the page does.
      var AD_KEYS = ['adPlacements', 'playerAds', 'adSlots',
                     'adBreakHeartbeatParams', 'adParams', 'adPlacementRenderer'];

      function stripAdFields(obj) {
        if (!obj || typeof obj !== 'object') { return obj; }
        for (var i = 0; i < AD_KEYS.length; i++) {
          if (AD_KEYS[i] in obj) {
            try { delete obj[AD_KEYS[i]]; } catch (e) {}
          }
        }
        if (obj.playerResponse) { stripAdFields(obj.playerResponse); }
        if (obj.response) { stripAdFields(obj.response); }

        // The walk below is only worth doing on feed-shaped payloads. The page
        // parses JSON constantly, and most of it has no item lists at all.
        if (obj.contents || obj.continuationContents || obj.onResponseReceivedActions ||
            obj.onResponseReceivedEndpoints || obj.onResponseReceivedCommands) {
          pruneAdItems(obj);
        }
        return obj;
      }

      // Feed ads have to go before the grid is built, not after.
      //
      // Hiding an ad in the DOM leaves the cell YouTube already allotted to it,
      // and a rich-grid row keeps a fixed number of cells — so a hidden ad shows
      // as blank space to the right and the row never refills. Dropping the item
      // from the response means the row is laid out without it in the first place.
      //
      // Items are matched on the shape of their renderer key rather than an
      // exact list, since YouTube renames these regularly.
      var AD_ITEM_KEY = /(adSlot|displayAd|inFeedAd|promotedSparkles|promotedVideo|compactPromotedVideo|statementBanner|bannerPromo|adsEngagementPanel|adLayout)/i;
      // `results` is where the watch page keeps its related list. Without it,
      // sidebar ads survive the response and have to be handled in the DOM.
      var LIST_KEYS = ['contents', 'items', 'continuationItems', 'results'];

      function itemRendererKeys(item) {
        var keys = Object.keys(item);
        var nested = item.richItemRenderer || item.richSectionRenderer;
        if (nested && nested.content) { keys = keys.concat(Object.keys(nested.content)); }
        return keys;
      }

      function isAdItem(item) {
        if (!item || typeof item !== 'object') { return false; }
        var keys = itemRendererKeys(item);
        for (var i = 0; i < keys.length; i++) {
          if (AD_ITEM_KEY.test(keys[i])) { return true; }
        }
        return false;
      }

      function pruneAdItems(node, depth) {
        depth = depth || 0;
        if (!node || typeof node !== 'object' || depth > 8) { return; }

        for (var i = 0; i < LIST_KEYS.length; i++) {
          var list = node[LIST_KEYS[i]];
          if (!Array.isArray(list) || !list.length) { continue; }
          var kept = [];
          for (var j = 0; j < list.length; j++) {
            if (!isAdItem(list[j])) { kept.push(list[j]); }
          }
          if (kept.length !== list.length) {
            try { node[LIST_KEYS[i]] = kept; } catch (e) {}
          }
        }

        for (var key in node) {
          var value = node[key];
          if (value && typeof value === 'object') { pruneAdItems(value, depth + 1); }
        }
      }

      // A global `var ytInitialPlayerResponse = {...}` in the page can replace the
      // accessor installed below with a plain data property, in which case the
      // setter never runs and a cold-loaded watch page keeps its ad placements —
      // which is exactly the shape of "only the first video shows an ad".
      // Sweeping the value directly catches that case whatever the cause.
      function stripInitialGlobals() {
        if (!options.blockAds) { return; }
        ['ytInitialPlayerResponse', 'ytInitialData'].forEach(function (name) {
          var value;
          try { value = window[name]; } catch (e) { return; }
          if (!value || typeof value !== 'object') { return; }
          var carriesAds = AD_KEYS.some(function (k) { return k in value; });
          if (!carriesAds) { return; }
          stripAdFields(value);
        });
      }

      function installAdStripper() {
        var nativeParse = JSON.parse;
        JSON.parse = function (text, reviver) {
          var value = nativeParse.call(this, text, reviver);
          return options.blockAds ? stripAdFields(value) : value;
        };

        if (window.Response && window.Response.prototype &&
            window.Response.prototype.json) {
          var nativeJSON = window.Response.prototype.json;
          window.Response.prototype.json = function () {
            var self = this;
            return nativeJSON.apply(self, arguments).then(function (value) {
              return options.blockAds ? stripAdFields(value) : value;
            });
          };
        }

        // The first video and the first feed on a cold load arrive as object
        // literals in the HTML rather than through JSON.parse.
        ['ytInitialPlayerResponse', 'ytInitialData'].forEach(function (name) {
          try {
            var initial;
            Object.defineProperty(window, name, {
              configurable: true,
              get: function () { return initial; },
              set: function (value) {
                initial = options.blockAds ? stripAdFields(value) : value;
              }
            });
          } catch (e) {}
        });
      }



      var segments = [];
      var options = {
        enabled: true, showNotice: true, noticeSeconds: 5, allowUnskip: true,
        showBar: true, showPanel: true, blockAds: true, hideShorts: false,
        quality: 'best'
      };
      installAdStripper();

      // Command-arrow is back/forward, except while typing — so focus changes
      // on inputs are reported to the app.
      function isEditable(node) {
        if (!node) { return false; }
        var name = node.nodeName;
        return name === 'INPUT' || name === 'TEXTAREA' || node.isContentEditable === true;
      }
      document.addEventListener('focusin', function (e) {
        post({ type: 'focus', editing: isEditable(e.target) });
      }, true);
      document.addEventListener('focusout', function () {
        post({ type: 'focus', editing: false });
      }, true);

      var suppressed = {};
      var currentVideo = null;
      var segmentsLoaded = false;
      var panelEl = null;
      var noticeTimer = null;

      function player() { return document.getElementById('movie_player'); }
      function media() {
        return document.querySelector('video.html5-main-video') || document.querySelector('video');
      }

      function humanDuration(seconds) {
        var total = Math.round(seconds);
        if (total < 60) { return total + 's'; }
        var m = Math.floor(total / 60), s = total % 60;
        if (m < 60) { return m + 'm ' + s + 's'; }
        return Math.floor(m / 60) + 'h ' + (m % 60) + 'm';
      }

      function timecode(seconds) {
        var total = Math.max(0, Math.round(seconds));
        var h = Math.floor(total / 3600), m = Math.floor((total % 3600) / 60), s = total % 60;
        var mm = (h > 0 && m < 10 ? '0' : '') + m;
        return (h > 0 ? h + ':' : '') + mm + ':' + (s < 10 ? '0' : '') + s;
      }

      // ---- Styling ---------------------------------------------------------
      var style = document.createElement('style');
      style.textContent = [
        '.ytplus-card{position:absolute;right:16px;bottom:76px;z-index:2000;display:flex;',
        'align-items:center;gap:10px;padding:10px 12px;border-radius:12px;',
        'background:rgba(28,28,30,.92);backdrop-filter:blur(20px);color:#fff;',
        'font:500 13px/1.35 -apple-system,BlinkMacSystemFont,"SF Pro Text",sans-serif;',
        'box-shadow:0 8px 28px rgba(0,0,0,.5);animation:ytplus-pop .18s ease-out;}',
        '@keyframes ytplus-pop{from{opacity:0;transform:translateY(6px)}to{opacity:1;transform:none}}',
        '.ytplus-dot{width:9px;height:9px;border-radius:50%;flex:0 0 auto;}',
        '.ytplus-sub{opacity:.6;font-weight:400;font-size:11px;}',
        '.ytplus-card button{all:unset;cursor:pointer;padding:5px 9px;border-radius:7px;',
        'background:rgba(255,255,255,.14);font-size:12px;font-weight:600;transition:background .12s;}',
        '.ytplus-card button:hover{background:rgba(255,255,255,.28);}',
        '.ytplus-skip{border:1.5px solid var(--ytplus-colour,#0d6)!important;',
        'background:rgba(255,255,255,.1)!important;}',
        '.ytplus-mark{position:absolute;top:0;height:100%;z-index:40;pointer-events:none;opacity:.9;}',
        '.ytplus-panel{margin:0 0 16px;padding:12px 14px;border-radius:12px;',
        'background:var(--yt-spec-badge-chip-background,rgba(255,255,255,.08));',
        'font-family:"Roboto","Arial",sans-serif;color:var(--yt-spec-text-primary,#fff);}',
        '.ytplus-panel h3{margin:0;font-size:14px;font-weight:600;display:flex;align-items:center;gap:8px;}',
        '.ytplus-panel .ytplus-count{opacity:.6;font-weight:400;font-size:12px;}',
        '.ytplus-row{display:flex;align-items:center;gap:10px;padding:6px 0;font-size:13px;}',
        '.ytplus-row .ytplus-time{opacity:.7;font-variant-numeric:tabular-nums;}',
        '.ytplus-row .ytplus-action{margin-left:auto;opacity:.55;font-size:12px;}',
        '.ytplus-row a{color:var(--yt-spec-call-to-action,#3ea6ff);cursor:pointer;font-size:12px;}',
        '.ytplus-empty{opacity:.6;font-size:12px;padding-top:6px;}',
        '#movie_player .ytp-pip-button{display:none!important;}',
        'html.ytplus-pip ytd-miniplayer{visibility:hidden!important;}'
      ].join('');
      (document.head || document.documentElement).appendChild(style);

      // ---- Which video are we on? -----------------------------------------
      function videoIdFromLocation() {
        var match = location.href.match(/[?&]v=([\\w-]{11})/);
        if (match) { return match[1]; }
        var shorts = location.pathname.match(/^\\/shorts\\/([\\w-]{11})/);
        return shorts ? shorts[1] : null;
      }

      function checkVideoChanged() {
        var id = videoIdFromLocation();
        if (id === currentVideo) { return; }
        currentVideo = id;
        qualityAppliedFor = null;
        segments = [];
        segmentsLoaded = false;
        suppressed = {};
        removeCard();
        clearMarks();
        panelEl = null;
        renderPanel();
        post({ type: 'video', id: id, title: document.title });
      }

      // YouTube is a single-page app; these are the events it fires on navigation.
      ['yt-navigate-finish', 'yt-page-data-updated', 'popstate'].forEach(function (name) {
        window.addEventListener(name, checkVideoChanged, true);
      });

      // ---- Marks on YouTube's own scrub bar --------------------------------
      function clearMarks() {
        var old = document.querySelectorAll('.ytplus-mark');
        for (var i = 0; i < old.length; i++) { old[i].remove(); }
      }

      function drawMarks() {
        var bar = document.querySelector('.ytp-progress-bar');
        var v = media();
        if (!bar || !v || !isFinite(v.duration) || v.duration <= 0) { return; }
        if (!options.showBar || !options.enabled) { clearMarks(); return; }

        var signature = segments.length + ':' + Math.round(v.duration);
        if (bar.getAttribute('data-ytplus') === signature) { return; }
        bar.setAttribute('data-ytplus', signature);
        clearMarks();

        for (var i = 0; i < segments.length; i++) {
          var s = segments[i];
          if (s.full || s.action === 'ignore') { continue; }
          var mark = document.createElement('div');
          mark.className = 'ytplus-mark';
          mark.style.left = (Math.max(0, Math.min(1, s.start / v.duration)) * 100) + '%';
          mark.style.width = s.poi ? '0.4%'
            : Math.max(0.25, ((s.end - s.start) / v.duration) * 100) + '%';
          mark.style.background = s.colour;
          bar.appendChild(mark);
        }
      }

      // ---- Cards over the video -------------------------------------------
      function removeCard() {
        var existing = document.querySelector('.ytplus-card');
        if (existing) { existing.remove(); }
        if (noticeTimer) { clearTimeout(noticeTimer); noticeTimer = null; }
      }

      function makeCard(segment) {
        var host = player();
        if (!host) { return null; }
        removeCard();
        var card = document.createElement('div');
        card.className = 'ytplus-card';
        var dot = document.createElement('span');
        dot.className = 'ytplus-dot';
        dot.style.background = segment.colour;
        card.appendChild(dot);
        host.appendChild(card);
        return card;
      }

      function showNotice(segment, restoreTime, saved) {
        if (!options.showNotice) { return; }
        var card = makeCard(segment);
        if (!card) { return; }

        var text = document.createElement('span');
        text.appendChild(document.createTextNode('Skipped ' + segment.label.toLowerCase()));
        text.appendChild(document.createElement('br'));
        var savedLine = document.createElement('span');
        savedLine.className = 'ytplus-sub';
        savedLine.textContent = 'Saved ' + humanDuration(saved);
        text.appendChild(savedLine);
        card.appendChild(text);

        if (options.allowUnskip) {
          var undo = document.createElement('button');
          undo.textContent = 'Unskip';
          undo.onclick = function () {
            suppressed[segment.uuid] = true;
            var v = media();
            if (v) { v.currentTime = restoreTime; }
            post({ type: 'unskipped', saved: saved });
            removeCard();
          };
          card.appendChild(undo);
        }

        var up = document.createElement('button');
        up.textContent = '👍';
        up.title = 'This segment is correct';
        up.onclick = function () { post({ type: 'vote', uuid: segment.uuid, up: true }); removeCard(); };
        card.appendChild(up);

        var down = document.createElement('button');
        down.textContent = '👎';
        down.title = 'This segment is wrong';
        down.onclick = function () { post({ type: 'vote', uuid: segment.uuid, up: false }); removeCard(); };
        card.appendChild(down);

        noticeTimer = setTimeout(removeCard, Math.max(1, options.noticeSeconds) * 1000);
      }

      var manualShownFor = null;

      function showSkipButton(segment) {
        if (manualShownFor === segment.uuid) { return; }
        manualShownFor = segment.uuid;
        var card = makeCard(segment);
        if (!card) { return; }
        card.style.setProperty('--ytplus-colour', segment.colour);

        var button = document.createElement('button');
        button.className = 'ytplus-skip';
        button.textContent = 'Skip ' + segment.label.toLowerCase();
        button.onclick = function () {
          var v = media();
          if (!v) { return; }
          var saved = Math.max(0, segment.end - v.currentTime);
          v.currentTime = segment.end + 0.05;
          post({ type: 'skipped', uuid: segment.uuid, saved: saved });
          removeCard();
        };
        card.appendChild(button);
      }

      // ---- Segment list under the video ------------------------------------
      //
      // It sits between the description and the comments. insertBefore throws
      // unless the reference node is a direct child, so each candidate is paired
      // with its own real parent rather than assuming a fixed nesting depth.
      function panelAnchor() {
        var comments = document.querySelector('#comments');
        if (comments && comments.parentNode) {
          return { parent: comments.parentNode, before: comments };
        }
        var metadata = document.querySelector('ytd-watch-metadata');
        if (metadata && metadata.parentNode) {
          return { parent: metadata.parentNode, before: metadata.nextSibling };
        }
        var below = document.querySelector('#below');
        if (below && below.parentNode) {
          return { parent: below.parentNode, before: below };
        }
        return null;
      }

      function renderPanel() {
        var existing = document.querySelector('.ytplus-panel');
        if (existing) { existing.remove(); }
        panelEl = null;
        if (!options.showPanel || !options.enabled || !currentVideo) { return; }

        var spot = panelAnchor();
        if (!spot) { return; }

        var panel = document.createElement('div');
        panel.className = 'ytplus-panel';

        var heading = document.createElement('h3');
        heading.appendChild(document.createTextNode('⏭ SponsorBlock'));
        var count = document.createElement('span');
        count.className = 'ytplus-count';
        count.textContent = segments.length === 1 ? '1 segment'
                                                  : segments.length + ' segments';
        heading.appendChild(count);
        panel.appendChild(heading);

        if (!segments.length) {
          var empty = document.createElement('div');
          empty.className = 'ytplus-empty';
          empty.textContent = segmentsLoaded
            ? 'No segments submitted for this video.'
            : 'Checking SponsorBlock…';
          panel.appendChild(empty);
        }

        for (var i = 0; i < segments.length; i++) {
          (function (s) {
            var row = document.createElement('div');
            row.className = 'ytplus-row';

            var dot = document.createElement('span');
            dot.className = 'ytplus-dot';
            dot.style.background = s.colour;
            row.appendChild(dot);

            var label = document.createElement('span');
            label.textContent = s.label;
            row.appendChild(label);

            var time = document.createElement('span');
            time.className = 'ytplus-time';
            time.textContent = s.full ? 'whole video'
              : timecode(s.start) + ' – ' + timecode(s.end);
            row.appendChild(time);

            var action = document.createElement('span');
            action.className = 'ytplus-action';
            action.textContent = s.actionLabel;
            row.appendChild(action);

            if (!s.full) {
              var jump = document.createElement('a');
              jump.textContent = 'Jump';
              jump.onclick = function () {
                var v = media();
                if (v) { v.currentTime = s.start; }
              };
              row.appendChild(jump);
            }
            panel.appendChild(row);
          })(segments[i]);
        }

        try {
          spot.parent.insertBefore(panel, spot.before);
          panelEl = panel;
        } catch (e) {
          // Layout moved under us; the next sweep re-attaches.
        }
      }

      // ---- Skipping, driven by the player's own clock ----------------------
      var mutedBySegment = false;

      function onTimeUpdate() {
        var v = media();
        if (!v) { return; }
        var p = player();
        var showingAd = !!(p && p.classList && p.classList.contains('ad-showing'));

        post({ type: 'state', playing: !v.paused && !v.ended,
               time: v.currentTime || 0, ad: showingAd });

        if (showingAd || !options.enabled) { return; }

        var time = v.currentTime;
        var active = null;
        for (var i = 0; i < segments.length; i++) {
          var s = segments[i];
          if (s.full || s.poi || suppressed[s.uuid] || s.action === 'ignore' ||
              s.action === 'showOnly') { continue; }
          if (time >= s.start && time < s.end) { active = s; break; }
        }

        if (!active) {
          if (mutedBySegment) { mutedBySegment = false; v.muted = false; }
          if (manualShownFor) { manualShownFor = null; removeCard(); }
          return;
        }

        if (active.action === 'skip') {
          var saved = Math.max(0, active.end - time);
          v.currentTime = active.end + 0.05;
          post({ type: 'skipped', uuid: active.uuid, saved: saved });
          showNotice(active, time, saved);
        } else if (active.action === 'mute') {
          if (!mutedBySegment) { mutedBySegment = true; v.muted = true; }
        } else if (active.action === 'manual') {
          showSkipButton(active);
        }
      }

      // Attaches to whichever <video> the page currently has.
      var wiredVideo = null;
      function wireVideo() {
        var v = media();
        if (!v || v === wiredVideo) { return; }
        wiredVideo = v;
        v.addEventListener('timeupdate', onTimeUpdate);
        v.addEventListener('enterpictureinpicture', function () {
          document.documentElement.classList.add('ytplus-pip');
          post({ type: 'pip', active: true });
        });
        v.addEventListener('leavepictureinpicture', function () {
          document.documentElement.classList.remove('ytplus-pip');
          poppedOutForAway = false;
          post({ type: 'pip', active: false });
        });
        v.addEventListener('loadedmetadata', function () {
          var bar = document.querySelector('.ytp-progress-bar');
          if (bar) { bar.removeAttribute('data-ytplus'); }
          drawMarks();
        });
      }

      // ---- Quality ---------------------------------------------------------
      //
      // getAvailableQualityLevels() returns the rungs this video actually has,
      // highest first. Asking for one it does not offer is ignored, so the
      // request falls back to the best on offer.
      //
      // Note that YouTube's "1080p Premium" (enhanced bitrate) is not a rung a
      // client can select: it is a paid entitlement the server grants, and it
      // simply is not present here for accounts without it.
      var qualityAppliedFor = null;

      function applyQuality() {
        if (options.quality === 'auto') { return; }
        if (qualityAppliedFor === currentVideo) { return; }

        var p = player();
        if (!p || !p.getAvailableQualityLevels || !p.setPlaybackQualityRange) { return; }
        var levels = p.getAvailableQualityLevels();
        if (!levels || !levels.length) { return; }

        var target = options.quality === 'best' ? levels[0]
                   : (levels.indexOf(options.quality) !== -1 ? options.quality : levels[0]);
        try {
          p.setPlaybackQualityRange(target, target);
          qualityAppliedFor = currentVideo;
        } catch (e) {}
      }

      // ---- Ads -------------------------------------------------------------
      var adSelectors = '.ytp-ad-skip-button, .ytp-ad-skip-button-modern, ' +
                        '.ytp-skip-ad-button, .ytp-ad-overlay-close-button';
      var lastAdJump = 0;
      var adJumps = 0;
      var adAttempts = 0;
      var adActive = false;
      var userMuted = false;
      var userRate = 1;

      function handleAds() {
        if (!options.blockAds) { return; }

        var button = document.querySelector(adSelectors);
        if (button && button.offsetParent !== null) {
          try { button.click(); } catch (e) {}
        }

        var p = player();
        var v = media();
        var showingAd = !!(p && p.classList && p.classList.contains('ad-showing'));


        if (!showingAd) {
          // Ad over: put playback back the way the user had it.
          if (adActive && v) {
            try { v.muted = userMuted; v.playbackRate = userRate; } catch (e) {}
          }
          adActive = false;
          lastAdJump = 0;
          return;
        }

        if (!adActive) {
          adActive = true;
          adAttempts = 0;
          userMuted = v ? v.muted : false;
          userRate = (v && v.playbackRate && v.playbackRate <= 4) ? v.playbackRate : 1;
        }
        if (!v) { return; }

        // Two ways out, because YouTube defends against each one differently.
        // Seeking to the end is instant when it is allowed; when the player
        // clamps it back, running the ad at 16× clears it in about a second.
        // Both are cheap, and the throttle keeps currentTime writes from making
        // the player re-buffer.
        try { v.muted = true; } catch (e) {}
        if (v.playbackRate < 16) {
          try { v.playbackRate = 16; } catch (e) {}
        }

        // Give up after a few attempts. If YouTube is clamping the seek there
        // is nothing further to gain, and retrying twice a second just makes
        // the player re-buffer.
        var now = Date.now();
        if (adAttempts < 6 && isFinite(v.duration) && v.duration > 0 &&
            v.currentTime < v.duration - 0.4 && now - lastAdJump > 1500) {
          lastAdJump = now;
          adAttempts++;
          adJumps++;
          try { v.currentTime = v.duration; } catch (e) {}
        }
      }

      // ---- Premium upsells and other overlays ------------------------------
      var promoRenderers = [
        'yt-mealbar-promo-renderer', 'ytd-mealbar-promo-renderer',
        'yt-upsell-dialog-renderer', 'ytd-enforcement-message-view-model'
      ].join(', ');

      var premiumWords = ['premium', 'ad-free', 'ad free', 'utan reklam', 'reklamfri',
                          'try it free', 'month free', 'ad blocker', 'annonsblock'];

      function looksLikePremium(node) {
        var text = (node.innerText || '').toLowerCase();
        if (!text) { return false; }
        for (var i = 0; i < premiumWords.length; i++) {
          if (text.indexOf(premiumWords[i]) !== -1) { return true; }
        }
        return false;
      }

      function pressDismiss(scope) {
        var buttons = scope.querySelectorAll('#dismiss-button, button, tp-yt-paper-button, yt-button-shape');
        for (var i = 0; i < buttons.length; i++) {
          var label = (buttons[i].innerText || buttons[i].getAttribute('aria-label') || '').toLowerCase();
          if (label.indexOf('no thanks') !== -1 || label.indexOf('dismiss') !== -1 ||
              label.indexOf('not now') !== -1 || label.indexOf('nej tack') !== -1 ||
              label.indexOf('close') !== -1) {
            try { buttons[i].click(); return true; } catch (e) {}
          }
        }
        return false;
      }

      // Removing an ad leaves the grid cell or shelf YouTube laid out for it
      // behind as a blank gap, so the wrapper goes too — but only when the ad is
      // genuinely all that wrapper holds. `ytd-item-section-renderer` is not a
      // per-ad wrapper: on a watch page a single one of them contains the whole
      // related-videos list, and on a search page a whole block of results, so
      // climbing to it blindly takes the sidebar out along with the ad.
      var adWrappers = 'ytd-rich-item-renderer, ytd-rich-section-renderer, ' +
                       'ytd-item-section-renderer, ytd-compact-video-renderer, ' +
                       '#player-ads, ytd-merch-shelf-renderer';
      var realContent = 'ytd-video-renderer, ytd-compact-video-renderer, ' +
                        'ytd-rich-item-renderer, ytd-playlist-renderer, ' +
                        'ytd-radio-renderer, ytd-channel-renderer, ' +
                        'ytd-compact-playlist-renderer, ytd-compact-radio-renderer, ' +
                        'ytd-reel-shelf-renderer, ytd-shelf-renderer, ' +
                        'ytd-continuation-item-renderer, yt-lockup-view-model';

      function removalTarget(ad) {
        var host = ad.closest(adWrappers);
        if (!host || host === ad) { return ad; }
        var content = host.querySelectorAll(realContent);
        for (var i = 0; i < content.length; i++) {
          if (!ad.contains(content[i])) { return ad; }
        }
        return host;
      }

      // YouTube renames its ad components regularly, and a renamed one is
      // invisible to both the selectors above and the response filter — it just
      // renders as an ordinary looking card. So feed cells are also matched on
      // what an ad cannot hide: its click-through goes to an ad server, and it
      // must carry a "Sponsored" badge.
      var AD_LINK = /googleadservices\\.com|doubleclick\\.net|\\/pagead\\/|[?&]adurl=/i;
      var AD_BADGE = 'ytd-ad-badge-view-model, ad-badge-view-model, ' +
                     '.badge-style-type-ad, ytd-ad-slot-renderer, ' +
                     'ytd-display-ad-renderer, ytd-in-feed-ad-layout-renderer';
      var SPONSOR_WORDS = ['sponsored', 'sponsrad', 'sponsoreret', 'sponsoroitu',
                           'gesponsert', 'gesponsord', 'sponsorisé', 'sponsorizzato',
                           'patrocinado', 'patrocinada', 'annonse', 'reklama'];
      var FEED_CELL = 'ytd-rich-item-renderer, ytd-rich-section-renderer, ' +
                      'ytd-compact-video-renderer, yt-lockup-view-model';
      // Short standalone labels only. Reading the whole card would delete a video
      // whose title merely mentions sponsorship.
      var BADGE_ROW = 'badge-shape, .badge, #byline-container, ' +
                      '.yt-content-metadata-view-model__metadata-row, ' +
                      'ytd-video-meta-block, #metadata-line';

      function isSponsoredCell(cell) {
        if (cell.querySelector(AD_BADGE)) { return true; }

        var links = cell.querySelectorAll('a[href]');
        for (var i = 0; i < links.length; i++) {
          if (AD_LINK.test(links[i].getAttribute('href') || '')) { return true; }
        }

        var rows = cell.querySelectorAll(BADGE_ROW);
        for (var j = 0; j < rows.length; j++) {
          var text = (rows[j].textContent || '').trim().toLowerCase();
          if (!text || text.length > 40) { continue; }
          for (var k = 0; k < SPONSOR_WORDS.length; k++) {
            if (text.indexOf(SPONSOR_WORDS[k]) !== -1) { return true; }
          }
        }
        return false;
      }

      // The grid recycles its cells, so a cell cannot be marked as checked once
      // and skipped forever — it may be handed different content later. Keying
      // the mark on the thumbnail link re-checks a cell whenever its content
      // changes, and ad cells have no video link so they are never skipped.
      function sweepSponsoredCells() {
        var cells = document.querySelectorAll(FEED_CELL);
        var removed = 0;
        for (var i = 0; i < cells.length; i++) {
          var cell = cells[i];
          var link = cell.querySelector('a#thumbnail[href], a.yt-lockup-view-model__content-image[href]');
          var key = link ? link.getAttribute('href') : '';
          if (key && cell.__ytplusKey === key) { continue; }
          cell.__ytplusKey = key;
          if (isSponsoredCell(cell)) {
            removalTarget(cell).remove();
            removed++;
          }
        }
        return removed;
      }

      // A popup has to be closed, not deleted. Its dialog holds a layer over the
      // whole page that takes every click, and only closing it takes that layer
      // down: deleting the message leaves an empty dialog open and the page
      // frozen behind it. YouTube keeps closed dialogs around for reuse, so
      // those are left in place.
      function closePopup(node) {
        var dialog = node.closest('tp-yt-paper-dialog');
        if (!dialog) { pressDismiss(node); node.remove(); return; }
        if (dialog.opened === false) { return; }
        pressDismiss(dialog);
        if (typeof dialog.close === 'function') { dialog.close(); return; }
        dialog.remove();
        var backdrops = document.querySelectorAll('tp-yt-iron-overlay-backdrop');
        for (var i = 0; i < backdrops.length; i++) { backdrops[i].remove(); }
      }

      function dismissPromos() {
        var known = document.querySelectorAll(promoRenderers);
        for (var i = 0; i < known.length; i++) { closePopup(known[i]); }

        // Modal dialogs are only touched when they are actually a Premium
        // pitch, so playlist, sign-in and settings dialogs are left alone.
        var dialogs = document.querySelectorAll('tp-yt-paper-dialog, yt-confirm-dialog-renderer');
        for (var j = 0; j < dialogs.length; j++) {
          if (looksLikePremium(dialogs[j])) { closePopup(dialogs[j]); }
        }

        if (!options.blockAds) { return; }

        var junk = document.querySelectorAll(
          '.ytp-ad-overlay-slot, .ytp-ad-overlay-container, #player-ads, ' +
          'ytd-ad-slot-renderer, ytd-in-feed-ad-layout-renderer, ' +
          'ytd-display-ad-renderer, ytd-companion-slot-renderer, ' +
          'ytd-promoted-sparkles-web-renderer, ytd-promoted-video-renderer, ' +
          'ytd-statement-banner-renderer, ytd-brand-video-shelf-renderer');
        var removed = 0;
        for (var n = 0; n < junk.length; n++) {
          removalTarget(junk[n]).remove();
          removed++;
        }
        removed += sweepSponsoredCells();

        // A rich-grid row keeps a fixed cell count, so pulling a cell out leaves
        // a hole. The grid re-chunks its rows on resize, which closes it.
        if (removed) {
          try { window.dispatchEvent(new Event('resize')); } catch (e) {}
        }
      }

      // ---- Static CSS for things we always hide ----------------------------
      var hideStyle = document.createElement('style');
      function refreshHideStyle() {
        var rules = [
          'yt-mealbar-promo-renderer, ytd-mealbar-promo-renderer, yt-upsell-dialog-renderer',
          '{display:none!important}',
          'ytd-guide-entry-renderer:has(a[href*="/premium"]),',
          'ytd-mini-guide-entry-renderer:has(a[href*="/premium"]),',
          'ytd-button-renderer:has(a[href*="/premium"]){display:none!important}'
        ];
        if (options.hideShorts) {
          rules.push('ytd-reel-shelf-renderer, ytd-rich-shelf-renderer[is-shorts],');
          rules.push('ytd-guide-entry-renderer:has(a[title="Shorts"]),');
          rules.push('ytd-mini-guide-entry-renderer:has(a[title="Shorts"]){display:none!important}');
        }
        if (options.blockAds) {
          rules.push('#player-ads, #masthead-ad, ytd-ad-slot-renderer,');
          rules.push('ytd-in-feed-ad-layout-renderer, ytd-display-ad-renderer,');
          rules.push('ytd-companion-slot-renderer, .ytp-ad-overlay-slot,');
          rules.push('ytd-promoted-sparkles-web-renderer, ytd-promoted-video-renderer,');
          rules.push('ytd-statement-banner-renderer{display:none!important}');
          // Collapse the container an ad was laid out in, not just the ad.
          rules.push('ytd-rich-item-renderer:has(ytd-ad-slot-renderer),');
          rules.push('ytd-rich-item-renderer:has(ytd-display-ad-renderer),');
          rules.push('ytd-rich-item-renderer:has(ytd-in-feed-ad-layout-renderer),');
          rules.push('ytd-rich-section-renderer:has(ytd-statement-banner-renderer),');
          // Nothing here may collapse a container that holds other videos:
          // the watch sidebar's whole related list is one item-section.
          rules.push('ytd-rich-item-renderer:empty, ytd-rich-section-renderer:empty');
          rules.push('{display:none!important}');
        }
        hideStyle.textContent = rules.join(' ');
        if (!hideStyle.parentNode) {
          (document.head || document.documentElement).appendChild(hideStyle);
        }
      }

      // ---- Picture in Picture ----------------------------------------------
      //
      // macOS's floating video window, which stays above other apps. YouTube
      // ships a button for it but keeps it hidden, so the bar gets one of ours
      // beside theater mode, and View › Pop Out Player drives the same toggle.
      // The app also pops a playing video out by itself when it is left, and
      // takes it back on return — but only a pop-out it started that way, so
      // one the user asked for stays put.
      var poppedOutForAway = false;

      function popOutForAway() {
        var v = media();
        if (!v || v.paused || document.pictureInPictureElement || !document.pictureInPictureEnabled) { return; }
        v.disablePictureInPicture = false;
        v.requestPictureInPicture().then(function () { poppedOutForAway = true; }, function () {});
      }

      function returnFromAway() {
        if (!poppedOutForAway) { return; }
        poppedOutForAway = false;
        if (document.pictureInPictureElement) { document.exitPictureInPicture().catch(function () {}); }
      }

      function togglePictureInPicture() {
        if (document.pictureInPictureElement) {
          document.exitPictureInPicture().catch(function () {});
          return;
        }
        var v = media();
        if (!v || !document.pictureInPictureEnabled) { return; }
        v.disablePictureInPicture = false;
        v.requestPictureInPicture().catch(function () {});
      }

      var POP_OUT_ICON = 'M3 4h18a2 2 0 0 1 2 2v12a2 2 0 0 1-2 2H3a2 2 0 0 1-2-2V6a2 2 0 0 1 ' +
                         '2-2Zm0 2v12h18V6H3Zm10 6h6v4h-6z';
      var popOutButton = null;

      // Built from elements rather than markup, because of Trusted Types. The
      // icon takes its rendered size from the button beside it.
      function buildPopOutButton(neighbour) {
        var ns = 'http://www.w3.org/2000/svg';
        var button = document.createElement('button');
        button.className = 'ytp-button ytplus-pip-button';
        button.setAttribute('aria-label', 'Pop out player (⌥⌘P)');
        button.setAttribute('title', 'Pop out player (⌥⌘P)');

        var model = neighbour.querySelector('svg');
        var svg = document.createElementNS(ns, 'svg');
        svg.setAttribute('viewBox', '0 0 24 24');
        svg.setAttribute('width', (model && model.getAttribute('width')) || '24');
        svg.setAttribute('height', (model && model.getAttribute('height')) || '24');
        svg.setAttribute('fill', 'currentColor');
        var path = document.createElementNS(ns, 'path');
        path.setAttribute('d', POP_OUT_ICON);
        svg.appendChild(path);
        button.appendChild(svg);

        button.addEventListener('click', function (event) {
          event.stopPropagation();
          // Otherwise the button keeps focus, and the next press of the space
          // bar pops the video out again instead of pausing it.
          button.blur();
          togglePictureInPicture();
        });
        return button;
      }

      // YouTube rebuilds the bar now and then, so the sweep puts the button back
      // whenever it has gone missing.
      function ensurePopOutButton() {
        if (!document.pictureInPictureEnabled) { return; }
        var neighbour = document.querySelector('#movie_player .ytp-size-button') ||
                        document.querySelector('#movie_player .ytp-fullscreen-button');
        if (!neighbour || !neighbour.parentNode) { return; }
        if (!popOutButton) { popOutButton = buildPopOutButton(neighbour); }
        if (popOutButton.nextSibling === neighbour) { return; }
        neighbour.parentNode.insertBefore(popOutButton, neighbour);
      }

      // ---- Keeping a playing video alive while browsing --------------------
      //
      // YouTube stops a video, and rewinds it, the moment its watch page is
      // left — unless its miniplayer has it. So when the page of a playing video
      // is left, the video is handed to the miniplayer first (YouTube's own `i`
      // key), and once that has taken over, navigation continues to where it was
      // going: the `i` key also sends YouTube back to the previous page, which
      // would otherwise win.
      var handoverTo = null;

      function miniplayerActive() {
        var app = document.querySelector('ytd-app');
        return !!app && app.hasAttribute('miniplayer-is-active');
      }

      function endpointURL(endpoint) {
        try { return endpoint.commandMetadata.webCommandMetadata.url || ''; } catch (e) { return ''; }
      }

      function fireNavigate(endpoint) {
        var app = document.querySelector('ytd-app');
        if (!app || typeof app.fire !== 'function') { return false; }
        app.fire('yt-navigate', { endpoint: endpoint });
        return true;
      }

      // The navigation is caught before YouTube acts on it, not at
      // yt-navigate-start: the `i` key starts a navigation of its own and only
      // hands over once that has finished, so with a second one already under
      // way the two collide and the miniplayer never opens.
      window.addEventListener('yt-navigate', function (event) {
        if (handoverTo || location.pathname !== '/watch' || miniplayerActive()) { return; }
        var endpoint = event.detail && event.detail.endpoint;
        var url = endpointURL(endpoint);
        // Another video simply loads into the same player.
        if (!url || url.indexOf('/watch') === 0) { return; }
        var v = media();
        if (!v || (v.paused && !document.pictureInPictureElement)) { return; }
        event.stopImmediatePropagation();
        handoverTo = endpoint;
        // YouTube ignores its hotkeys while a text field has focus, which is
        // the case when the page is left through the search box.
        if (document.activeElement && document.activeElement.blur) { document.activeElement.blur(); }
        document.dispatchEvent(new KeyboardEvent('keydown',
          { key: 'i', code: 'KeyI', keyCode: 73, bubbles: true }));
        var tries = 0;
        (function continueWhenReady() {
          // Should the miniplayer not take it, the navigation still goes ahead.
          if (!miniplayerActive() && ++tries <= 40) { setTimeout(continueWhenReady, 100); return; }
          var target = handoverTo;
          if (location.pathname + location.search !== endpointURL(target)) { fireNavigate(target); }
          handoverTo = null;
        })();
      }, true);

      // ---- YouTube's top row as the window's title bar ---------------------
      //
      // The window has no title bar of its own. The traffic lights sit on
      // YouTube's top row, which makes room for them, and back and forward join
      // the row beside the logo.
      var chrome = { lights: 0, back: false, forward: false };
      var chromeStyle = document.createElement('style');
      var historyButtons = null;

      function refreshChromeStyle() {
        var rules = [
          '.ytplus-history{display:flex;align-items:center;margin-left:12px;flex:none;}',
          '.ytplus-history button{width:36px;height:36px;padding:6px;border:0;border-radius:50%;',
          'background:transparent;color:var(--yt-sys-color-baseline--text-primary,var(--yt-spec-text-primary,#808080));cursor:pointer;',
          'transition:opacity .15s,background-color .15s;}',
          '.ytplus-history button:hover{background:rgba(127,127,127,.2);}',
          '.ytplus-history button:active{background:rgba(127,127,127,.35);}',
          '.ytplus-history button:disabled{opacity:.3;background:transparent;cursor:default;}',
          '.ytplus-history svg{display:block;width:24px;height:24px;pointer-events:none;}'
        ];
        if (chrome.lights) {
          // The menu that slides in over the page has its own copy of the row.
          rules.push('ytd-masthead #container.ytd-masthead, tp-yt-app-drawer #header.ytd-app');
          rules.push('{padding-left:' + (chrome.lights + 10) + 'px!important;}');
          // That copy is only as wide as the menu, so the country code beside
          // the logo has to give way for the logo to stay where it was.
          rules.push('tp-yt-app-drawer #header #guide-button{flex:none;}');
          rules.push('tp-yt-app-drawer #header #country-code{display:none!important;}');
        }
        chromeStyle.textContent = rules.join(' ');
        if (!chromeStyle.parentNode) {
          (document.head || document.documentElement).appendChild(chromeStyle);
        }
      }

      function buildHistoryButton(label, d, message) {
        var ns = 'http://www.w3.org/2000/svg';
        var button = document.createElement('button');
        button.setAttribute('aria-label', label);
        button.setAttribute('title', label);
        var svg = document.createElementNS(ns, 'svg');
        svg.setAttribute('viewBox', '0 0 24 24');
        var path = document.createElementNS(ns, 'path');
        path.setAttribute('d', d);
        path.setAttribute('fill', 'none');
        path.setAttribute('stroke', 'currentColor');
        path.setAttribute('stroke-width', '2');
        path.setAttribute('stroke-linecap', 'round');
        path.setAttribute('stroke-linejoin', 'round');
        svg.appendChild(path);
        button.appendChild(svg);
        button.addEventListener('click', function () {
          button.blur();
          post({ type: message });
        });
        return button;
      }

      function ensureHistoryButtons() {
        var logo = document.querySelector('ytd-masthead #start ytd-topbar-logo-renderer');
        if (!logo || !logo.parentNode) { return; }
        if (!historyButtons) {
          historyButtons = document.createElement('div');
          historyButtons.className = 'ytplus-history';
          historyButtons.appendChild(buildHistoryButton('Back (⌘←)', 'M15 5l-7 7 7 7', 'back'));
          historyButtons.appendChild(buildHistoryButton('Forward (⌘→)', 'M9 5l7 7-7 7', 'forward'));
          refreshHistoryButtons();
        }
        if (historyButtons.previousSibling !== logo) {
          logo.parentNode.insertBefore(historyButtons, logo.nextSibling);
        }
      }

      function refreshHistoryButtons() {
        if (!historyButtons) { return; }
        historyButtons.children[0].disabled = !chrome.back;
        historyButtons.children[1].disabled = !chrome.forward;
      }

      // Whether a press landed on an empty part of the top row, or, on pages
      // without one such as the sign-in screens, of the strip a title bar
      // would have covered.
      function onEmptyTitleBar(event) {
        if (event.button !== 0) { return false; }
        var path = event.composedPath(), inRow = false;
        for (var i = 0; i < path.length; i++) {
          var el = path[i];
          if (!el || el.nodeType !== 1) { continue; }
          var tag = el.tagName.toLowerCase();
          if (/^(a|button|input|textarea|select|label|video|yt-searchbox|ytd-searchbox)$/.test(tag) ||
              el.isContentEditable || /^(button|link|combobox|textbox|menu|listbox)$/.test(el.getAttribute('role') || '')) {
            return false;
          }
          if (tag === 'ytd-masthead' || (el.id === 'header' && el.closest('tp-yt-app-drawer'))) {
            inRow = true;
            break;
          }
        }
        return inRow || (!document.querySelector('ytd-masthead') && event.clientY < 40);
      }

      // The window only starts moving once the pointer does, so a plain click
      // there still reaches the page and closes an open menu.
      var pressedAt = null;
      window.addEventListener('mousedown', function (event) {
        pressedAt = onEmptyTitleBar(event) ? { x: event.screenX, y: event.screenY } : null;
        if (!pressedAt) { return; }
        // Keeps the drag from selecting text along the way. It also keeps focus
        // where it was, so a text field is left by hand.
        event.preventDefault();
        if (isEditable(document.activeElement)) { document.activeElement.blur(); }
      }, true);
      window.addEventListener('mousemove', function (event) {
        if (!pressedAt) { return; }
        if (!(event.buttons & 1)) { pressedAt = null; return; }
        if (Math.abs(event.screenX - pressedAt.x) + Math.abs(event.screenY - pressedAt.y) < 3) { return; }
        pressedAt = null;
        post({ type: 'drag' });
      }, true);
      window.addEventListener('mouseup', function () { pressedAt = null; }, true);

      // ---- One throttled observer instead of a polling loop ----------------
      var pending = false;
      function scheduleSweep() {
        if (pending) { return; }
        pending = true;
        setTimeout(function () {
          pending = false;
          try {
            stripInitialGlobals();
            checkVideoChanged();
            wireVideo();
            handleAds();
            applyQuality();
            dismissPromos();
            drawMarks();
            ensurePopOutButton();
            ensureHistoryButtons();
          } catch (e) {
            // One failing step must not take the rest of the sweep with it.
          }
          // YouTube rebuilds #below as it navigates, which takes the panel
          // with it, so put it back whenever it has gone missing.
          try {
            if (currentVideo && options.showPanel && options.enabled) {
              if (panelEl && !panelEl.isConnected) {
                // YouTube detached it during a re-render. Putting the existing
                // node back costs far less than rebuilding the whole list, and
                // this happens roughly once a second while watching.
                var spot = panelAnchor();
                if (spot) { spot.parent.insertBefore(panelEl, spot.before); }
              } else if (!panelEl) {
                renderPanel();
              }
             
            }
          } catch (e) {
            // As above.
          }
        }, 300);
      }

      new MutationObserver(scheduleSweep)
        .observe(document.documentElement, { childList: true, subtree: true });

      setInterval(scheduleSweep, 1000);

      // ---- Swift entry points ---------------------------------------------
      window.__ytplus = {
        setSegments: function (list) {
          segments = list || [];
          segmentsLoaded = true;
          suppressed = {};
          manualShownFor = null;
          var bar = document.querySelector('.ytp-progress-bar');
          if (bar) { bar.removeAttribute('data-ytplus'); }
          drawMarks();
          renderPanel();
        },
        setOptions: function (next) {
          var previousQuality = options.quality;
          for (var key in next) { options[key] = next[key]; }
          if (options.quality !== previousQuality) { qualityAppliedFor = null; }
          refreshHideStyle();
          var bar = document.querySelector('.ytp-progress-bar');
          if (bar) { bar.removeAttribute('data-ytplus'); }
          drawMarks();
          renderPanel();
        },
        setChrome: function (next) {
          chrome = next;
          refreshChromeStyle();
          refreshHistoryButtons();
        },
        seek: function (seconds) {
          var v = media();
          if (v) { v.currentTime = seconds; }
        },
        togglePictureInPicture: togglePictureInPicture,
        popOutForAway: popOutForAway,
        returnFromAway: returnFromAway,
        // Navigates the way YouTube's own links do, without reloading the page,
        // so a playing video carries on in the miniplayer. False when YouTube's
        // router is not there, and the caller loads the page instead.
        navigate: function (url, browseId) {
          return fireNavigate({
            commandMetadata: { webCommandMetadata: { url: url,
              webPageType: browseId.indexOf('VL') === 0 ? 'WEB_PAGE_TYPE_PLAYLIST' : 'WEB_PAGE_TYPE_BROWSE' } },
            browseEndpoint: { browseId: browseId }
          });
        },
        togglePlay: function () {
          var p = player();
          var v = media();
          if (!v) { return; }
          if (v.paused) { p && p.playVideo ? p.playVideo() : v.play(); }
          else { p && p.pauseVideo ? p.pauseVideo() : v.pause(); }
        }
      };

      refreshHideStyle();
      refreshChromeStyle();
      stripInitialGlobals();
      scheduleSweep();
      // Asks the app for the state of the window, before the page first draws.
      post({ type: 'ready' });
    })();
    """
}
