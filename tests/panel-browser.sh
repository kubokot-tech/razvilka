#!/bin/sh
# Check the controls that depend on real browser form serialization and navigation events.
set -eu
input=$1
work=$2
browser=${CHROME_BIN:-}
if [ -z "$browser" ]; then
    for candidate in google-chrome chromium chromium-browser '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome'; do
        if command -v "$candidate" >/dev/null; then browser=$candidate; break; fi
    done
fi
if [ -z "$browser" ]; then echo 'SKIP: browser checks (Chrome/Chromium unavailable)'; exit 0; fi
page=$work/panel-browser.html
sed -n '/^<!doctype/,$p' "$input" | sed '/<\/body>/,$d' > "$page"
cat >> "$page" <<'HTML'
</main>
<script>
window.addEventListener('pageshow', function runChecks(event) {
    if (event.persisted) return;
    const toast = document.getElementById('operation-status');
    const attempts = [];
    document.addEventListener('submit', event => {
        const data = new FormData(event.target, event.submitter);
        attempts.push({blocked: event.defaultPrevented, data});
        event.preventDefault();
    });
    function check(value, message) { if (!value) throw new Error(message); }
    try {
        check(toast.hidden, 'progress visible before submit');
        const power = document.querySelector('.power-control button');
        check(power && power.getBoundingClientRect().bottom < innerHeight, 'power button below the fold');
        check(document.querySelector('.hero').contains(power), 'power control outside status');
        check(document.documentElement.scrollWidth <= innerWidth, 'horizontal overflow');
        const vpn = document.querySelector('select[name="vpn_if"]');
        check(vpn && !vpn.disabled && vpn.value === 'opkgtun0', 'missing primary interface selection');
        vpn.closest('details').querySelector('summary').click();
        vpn.focus();
        check(document.activeElement === vpn, 'VPN selector is not focusable after opening settings');
        check(Array.from(vpn.labels).some(label => label.textContent.trim()), 'unlabelled VPN selector');
        const bounds = vpn.getBoundingClientRect();
        check(innerWidth <= 600 && bounds.width > 0 && bounds.left >= 0 && bounds.right <= innerWidth,
            'VPN selector clipped at mobile width');
        vpn.value = 'nwg1';
        for (const [selector, key, value] of [
            ['.power-control button', 'action', 'stop'],
            ['button[value="device_delete"]', 'action', 'device_delete'],
            ['button[name="add_google"]', 'add_google', '1'],
            ['form[aria-labelledby="vpn-role-title"] button[type="submit"]', 'vpn_if', 'nwg1']
        ]) {
            const button = document.querySelector(selector);
            button.form.requestSubmit(button);
            const first = attempts.pop();
            check(!first.blocked && first.data.get(key) === value, 'lost submitter: ' + value);
            if (key === 'vpn_if') check(first.data.get('action') === 'vpn_select_save', 'missing VPN action');
            check(!toast.hidden && button.form.getAttribute('aria-busy') === 'true', 'missing feedback');
            button.form.requestSubmit(button);
            check(attempts.pop().blocked, 'duplicate submitted');
            window.dispatchEvent(new PageTransitionEvent('pageshow', {persisted:true}));
            check(toast.hidden && !button.form.hasAttribute('aria-busy'), 'back navigation left the form busy');
        }
        check(getComputedStyle(document.querySelector('.progress-arc')).animationName === 'none', 'reduced motion');
        document.body.dataset.testResult = 'pass';
    } catch (error) { document.body.dataset.testResult = error.message; }
});
</script></body></html>
HTML
"$browser" --headless --disable-gpu --no-first-run --no-default-browser-check \
    --user-data-dir="$work/chrome" --window-size=390,860 --force-prefers-reduced-motion \
    --dump-dom "file://$page" > "$work/browser-result" 2>"$work/browser-log"
if ! grep -Fq '<body data-test-result="pass">' "$work/browser-result"; then
    sed -n 's/.*<body data-test-result="\([^"]*\)">.*/Browser regression: \1/p' "$work/browser-result" >&2
    exit 1
fi
