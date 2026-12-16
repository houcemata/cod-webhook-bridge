import math
"""Drive Page's monthly pay in the stock app locally against local PostgREST (fake data; seed accrues from Nov).
Never touches live Supabase. Usage: STOCK_JWT_SECRET_FILE=... SHOTS=... python page_check.py"""
import os
src = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), 'money_check.py')).read().split('with sync_playwright() as p:')[0]
exec(src)  # shared helpers: check, token, wire, rest, OVERFLOW_JS, results

def mil(v):
    """same as mil() in stock.html: 1m = 10,000 DZD, up to 2 decimals, lowercase m"""
    r = math.floor(float(v or 0) / 100 + 0.5) / 100
    a = abs(r)
    s = f"{a:,.2f}".rstrip('0').rstrip('.')
    return ('−' if r < 0 else '') + s + 'm'

def rpc(page, name, body='{}'):
    return page.request.post(REST + '/rpc/' + name, headers={'Authorization': 'Bearer ' + token(ADMIN), 'Content-Type': 'application/json'}, data=body).json()

with sync_playwright() as p:
    b = p.chromium.launch(channel='chrome', headless=True)
    for width, height, tag in [(390, 844, 'mobile'), (1280, 900, 'desktop')]:
        ctx = b.new_context(viewport={'width': width, 'height': height}, device_scale_factor=2 if width < 500 else 1, is_mobile=width < 500, has_touch=width < 500, timezone_id='Africa/Algiers')
        page = ctx.new_page(); log = {'rpc': [], 'stray': []}; errors = []
        page.on('console', lambda m: errors.append(m.text) if m.type == 'error' else None)
        page.on('pageerror', lambda e: errors.append(str(e)))
        wire(page, ADMIN, log)
        page.goto(BASE + '/stock.html#finances')
        page.fill('#email', ADMIN['email']); page.fill('#password', 'x'); page.click('#login-btn')
        page.wait_for_selector('#f-owe .owe-line'); page.wait_for_load_state('networkidle')
        bal = rest(page, '/debt_balances?name=eq.Page&select=accrued,paid,balance')[0]
        acc = rpc(page, 'page_accruals')
        check(f'{tag}: Page accrued = arrived months x 20,000', float(bal['accrued']) == 20000 * len(acc) and len(acc) >= 1, (bal, acc))
        row = page.locator('#f-owe [data-cred]', has_text='Page')
        check(f'{tag}: Page row shows her balance', row.count() == 1 and mil(bal['balance']) in row.inner_text(), row.inner_text() if row.count() else None)
        row.click(); page.wait_for_selector('#sheet-body .totals')
        sheet = page.inner_text('#sheet-body')
        check(f'{tag}: Page ledger explains the automatic monthly pay', f"{len(acc)} month" in sheet and 'last day' in sheet, sheet[:300])
        if tag == 'mobile': page.screenshot(path=f'{SHOTS}/{tag}-page-ledger.png')
        page.click('#sheet-close')
        pr = rpc(page, 'profit_by_day', '{"p_from":"2026-11-30","p_to":"2026-11-30"}')[0]
        check(f'{tag}: profit counts 20,000 Page pay on 30 Nov, inside money_out', float(pr['page']) == 20000 and float(pr['money_out']) == float(pr['expenses']) + float(pr['production']) + float(pr['confirmatrice']) + 20000, pr)
        bad = page.evaluate(OVERFLOW_JS); check(f'{tag}: finances fits without overflow', not bad, bad)
        page.click('#top-tabs [data-tab="money"]'); page.wait_for_selector('[data-madd]')
        page.click('[data-madd]'); page.wait_for_selector('#ma-cat')
        page.select_option('#ma-cat', 'employees payment'); page.select_option('#ma-person', 'page')
        how = page.inner_text('#ma-how')
        check(f'{tag}: paying page says it pays her debt, not profit', 'Pays down the Page debt' in how and '2m monthly pay' in how, how)
        legend = page.inner_text('.legend')
        check(f'{tag}: legend explains page pay', 'page pay' in legend.lower())
        if tag == 'mobile': page.screenshot(path=f'{SHOTS}/{tag}-page-pay-entry.png')
        page.click('#sheet-close')
        check(f'{tag}: no console errors', not errors, errors)
        check(f'{tag}: no request escaped to live', not log['stray'], log['stray'])
        ctx.close()
    b.close()
print(f'passed {sum(1 for _, ok in results if ok)}/{len(results)}')
