"""Drive Page's monthly pay in the stock app locally against local PostgREST (fake data; seed accrues from Nov).
Never touches live Supabase. Usage: STOCK_JWT_SECRET_FILE=... SHOTS=... python page_check.py"""
import os
src = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), 'money_check.py')).read().split('with sync_playwright() as p:')[0]
exec(src)  # shared helpers: check, token, wire, rest, OVERFLOW_JS, results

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
        page.goto(BASE + '/stock.html#finances/debts')
        page.fill('#email', ADMIN['email']); page.fill('#password', 'x'); page.click('#login-btn')
        page.wait_for_selector('.due-group'); page.wait_for_load_state('networkidle')
        bal = rest(page, '/debt_balances?name=eq.Page&select=accrued,paid,balance')[0]
        acc = rpc(page, 'page_accruals')
        check(f'{tag}: Page accrued = arrived months x 20,000', float(bal['accrued']) == 20000 * len(acc) and len(acc) >= 1, (bal, acc))
        row = page.locator('.due-group .li', has_text='Page')
        check(f'{tag}: Page row shows her balance', row.count() == 1 and f"{round(float(bal['balance'])):,} DA" in row.inner_text(), row.inner_text() if row.count() else None)
        row.click(); page.wait_for_selector('#sheet-body .totals')
        sheet = page.inner_text('#sheet-body')
        check(f'{tag}: Page ledger explains the automatic monthly pay', f"{len(acc)} month" in sheet and 'last day' in sheet, sheet[:300])
        if tag == 'mobile': page.screenshot(path=f'{SHOTS}/{tag}-page-ledger.png')
        page.click('#sheet-close')
        page.click(('#bottom-tabs' if width < 761 else '#top-tabs') + ' [data-tab="finances"]'); page.wait_for_selector('.due-group')
        page.click('[data-seg-fin="profit"], [data-fin="profit"], button:has-text("Profit")'); page.wait_for_selector('#p-month')
        page.fill('#p-month', '2026-11'); page.dispatch_event('#p-month', 'change'); page.wait_for_selector('#p-body table'); page.wait_for_load_state('networkidle')
        pr = rpc(page, 'profit_by_day', '{"p_from":"2026-11-30","p_to":"2026-11-30"}')[0]
        check(f'{tag}: profit counts 20,000 Page pay on 30 Nov, inside money_out', float(pr['page']) == 20000 and float(pr['money_out']) == float(pr['expenses']) + float(pr['production']) + float(pr['confirmatrice']) + 20000, pr)
        if width > 760:
            hdr = page.eval_on_selector_all('#p-body thead th', 'h => h.map(x => x.textContent)')
            cells = page.locator('#p-body tbody tr').first.locator('td').all_inner_texts()
            check(f'{tag}: profit table has a Page column with 20,000 on 30 Nov', 'Page' in hdr and cells[hdr.index('Page')] == '20,000', (hdr, cells))
            page.screenshot(path=f'{SHOTS}/{tag}-page-profit.png', full_page=True)
        bad = page.evaluate(OVERFLOW_JS); check(f'{tag}: profit fits without overflow', not bad, bad)
        page.click(('#bottom-tabs' if width < 761 else '#top-tabs') + ' [data-tab="money"]'); page.wait_for_selector('[data-madd]')
        page.click('[data-madd]'); page.wait_for_selector('#ma-cat')
        page.select_option('#ma-cat', 'employees payment'); page.select_option('#ma-person', 'page')
        how = page.inner_text('#ma-how')
        check(f'{tag}: paying page says it pays her debt, not profit', 'Pays down the Page debt' in how and '20,000 DA monthly pay' in how, how)
        legend = page.inner_text('.legend')
        check(f'{tag}: legend explains page pay', 'page pay' in legend.lower())
        if tag == 'mobile': page.screenshot(path=f'{SHOTS}/{tag}-page-pay-entry.png')
        page.click('#sheet-close')
        check(f'{tag}: no console errors', not errors, errors)
        check(f'{tag}: no request escaped to live', not log['stray'], log['stray'])
        ctx.close()
    b.close()
print(f'passed {sum(1 for _, ok in results if ok)}/{len(results)}')
