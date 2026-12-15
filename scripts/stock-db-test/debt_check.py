"""Drive the Debts split (Finances > Debts) locally against local PostgREST (fake data).
Never touches live Supabase. Usage: STOCK_JWT_SECRET_FILE=... SHOTS=... python debt_check.py"""
import os
src = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), 'money_check.py')).read().split('with sync_playwright() as p:')[0]
exec(src)  # shared helpers: check, token, wire, rest, OVERFLOW_JS, results

with sync_playwright() as p:
    b = p.chromium.launch(channel='chrome', headless=True)
    for width, height, tag in [(390, 844, 'mobile'), (360, 780, 'small'), (1280, 900, 'desktop')]:
        ctx = b.new_context(viewport={'width': width, 'height': height}, device_scale_factor=2 if width < 500 else 1, is_mobile=width < 500, has_touch=width < 500, timezone_id='Africa/Algiers')
        page = ctx.new_page(); log = {'rpc': [], 'stray': []}; errors = []
        page.on('console', lambda m: errors.append(m.text) if m.type == 'error' else None)
        page.on('pageerror', lambda e: errors.append(str(e)))
        wire(page, ADMIN, log)
        page.goto(BASE + '/stock.html#finances/debts')
        page.fill('#email', ADMIN['email']); page.fill('#password', 'x'); page.click('#login-btn')
        page.wait_for_selector('.due-group'); page.wait_for_load_state('networkidle'); page.wait_for_timeout(300)
        rows = page.request.post(REST + '/rpc/debts_due', headers={'Authorization': 'Bearer ' + token(ADMIN), 'Content-Type': 'application/json'}, data='{}').json()
        groups = page.locator('.due-group')
        check(f'{tag}: two groups, due first', groups.count() == 2 and 'Due now / this week' in groups.nth(0).inner_text() and 'Later' in groups.nth(1).inner_text())
        for i, bucket in enumerate(['due', 'later']):
            want = [r for r in rows if r['bucket'] == bucket]
            g = groups.nth(i)
            total = g.locator('.sec-head p b').inner_text().replace(',', '').replace(' DA', '')
            check(f'{tag}: {bucket} total = sum of its creditors', float(total) == round(sum(float(r['balance']) for r in want)), (total, [r['balance'] for r in want]))
            names = [x.split('\n')[0].replace(' due today', '').strip() for x in g.locator('.li .main b').all_inner_texts()]
            check(f'{tag}: {bucket} lists the right creditors in order', names == [r['name'] for r in want], (names, [r['name'] for r in want]))
        txt = page.inner_text('#due-split')
        check(f'{tag}: rows show schedule and next pay day', 'Every Thursday, next' in txt and 'Every other Thursday, next' in txt and 'Month end, next' in txt, txt[:200])
        auto = [r for r in rows if r['name'] == 'Autocollant']
        check(f'{tag}: Autocollant listed only because it is owed, under Later', (not auto) or (auto[0]['bucket'] == 'later' and 'No set pay day' in txt))
        bad = page.evaluate(OVERFLOW_JS)
        check(f'{tag}: debts screen fits without overflow or wrapping', not bad, bad)
        if tag != 'small':
            page.add_style_tag(content='.bottom-nav{position:static!important}.toast{display:none!important}')
            page.screenshot(path=f'{SHOTS}/{tag}-debts-split.png', full_page=True)
            page.click('.due-group .li[data-cred]'); page.wait_for_selector('#sheet-body .totals')
            check(f'{tag}: tapping a creditor still opens its ledger', page.is_visible('#sheet-body .totals')); page.click('#sheet-close')
        page.click(('#bottom-tabs' if width < 761 else '#top-tabs') + ' [data-tab="money"]'); page.wait_for_selector('[data-madd]')
        page.click('[data-madd]'); page.wait_for_selector('#ma-cat')
        labels = page.eval_on_selector_all('#ma-cat option:not([disabled])', 'o => o.map(x => x.textContent)')
        check(f'{tag}: investor payment no longer marked proposed', 'investor payment' in labels and not any('proposed' in l for l in labels), labels)
        page.click('#sheet-close')
        check(f'{tag}: no console errors', not errors, errors)
        check(f'{tag}: no request escaped to live', not log['stray'], log['stray'])
        ctx.close()
    b.close()
print(f'passed {sum(1 for _, ok in results if ok)}/{len(results)}')
