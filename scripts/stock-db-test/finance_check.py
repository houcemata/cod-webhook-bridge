import math
"""Drive the one-screen Finances tab and the top pill nav locally against local PostgREST (fake data).
Never touches live Supabase. Usage: STOCK_JWT_SECRET_FILE=... SHOTS=... python finance_check.py"""
import json, os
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
money = mil
TABS = ['Overview', 'Money', 'Batches', 'Stock', 'Finances', 'Settings']

def open_fin(page, width, height, tag, ctx_opts, b, tweak=None):
    ctx = b.new_context(viewport={'width': width, 'height': height}, **ctx_opts)
    page = ctx.new_page(); log = {'rpc': [], 'stray': []}; errors = []
    page.on('console', lambda m: errors.append(m.text) if m.type == 'error' else None)
    page.on('pageerror', lambda e: errors.append(str(e)))
    wire(page, ADMIN, log)
    if tweak: tweak(page)
    page.goto(BASE + '/stock.html#finances')
    page.fill('#email', ADMIN['email']); page.fill('#password', 'x'); page.click('#login-btn')
    page.wait_for_selector('#f-owe .owe-line'); page.wait_for_load_state('networkidle'); page.wait_for_timeout(300)
    return ctx, page, log, errors

def local_fetch(route):
    """fetch from LOCAL PostgREST only (the app's request names the live host; never send it there)"""
    req = route.request
    assert req.url.startswith(LIVE + '/rest/v1/'), req.url
    headers = {k: v for k, v in req.headers.items() if k.lower() in ('authorization', 'prefer', 'accept', 'content-type', 'content-profile', 'accept-profile')}
    return route.fetch(url=REST + req.url[len(LIVE + '/rest/v1'):], headers=headers, method=req.method, post_data=req.post_data)

def snap_tweak(fn):
    """rewrite noest_snapshots rows the app reads (simulates live before the migration / before tonight)"""
    def t(page):
        def h(route):
            resp = local_fetch(route); body = resp.json()
            rows = body if isinstance(body, list) else [body]
            for r in rows:
                if isinstance(r, dict): fn(r)
            route.fulfill(response=resp, body=json.dumps(body))
        page.route(LIVE + '/rest/v1/noest_snapshots*', h)
    return t

with sync_playwright() as p:
    b = p.chromium.launch(channel='chrome', headless=True)
    for width, height, tag in [(390, 844, 'mobile'), (360, 780, 'small'), (1280, 900, 'desktop')]:
        opts = dict(device_scale_factor=2 if width < 500 else 1, is_mobile=width < 500, has_touch=width < 500, timezone_id='Africa/Algiers')
        ctx, page, log, errors = open_fin(page=None, width=width, height=height, tag=tag, ctx_opts=opts, b=b)
        # nav: one pill row at the top, no bottom bar
        names = page.eval_on_selector_all('#top-tabs [role=tab]', 'b => b.map(x => x.textContent)')
        check(f'{tag}: top nav is a tablist with the 6 main tabs', page.get_attribute('#top-tabs', 'role') == 'tablist' and names == TABS, names)
        sel = page.eval_on_selector_all('#top-tabs [aria-selected=true]', 'b => b.map(x => x.textContent)')
        check(f'{tag}: Finances pill is the selected tab', sel == ['Finances'], sel)
        check(f'{tag}: no bottom bar', page.locator('.bottom-nav, #bottom-tabs').count() == 0 and page.evaluate("[...document.querySelectorAll('nav')].every(n => getComputedStyle(n).position !== 'fixed')"))
        vis = page.evaluate("(() => { const n = document.getElementById('top-tabs').getBoundingClientRect(), t = document.querySelector('#top-tabs [aria-selected=true]').getBoundingClientRect(); return t.left >= n.left - 1 && t.right <= n.right + 1 })()")
        check(f'{tag}: selected pill scrolled into view', vis)
        check(f'{tag}: old Debts/Noest/Pipeline/Profit sub-tabs gone', page.locator('[data-seg="fin"]').count() == 0)
        # 1 cash
        cash = rest(page, '/money_cash?select=balance')[0]['balance']
        hand = rest(page, '/cash_in_hand?select=*')[0]
        ctxt = page.inner_text('#f-cash')
        kv = dict(page.eval_on_selector_all('#f-cash .kv > div', 'l => l.map(d => [d.querySelector("dt").textContent.trim(), d.querySelector("dd").textContent.trim()])'))
        check(f'{tag}: Cash in hand card title', page.inner_text('#f-cash h3') == 'Cash in hand', page.inner_text('#f-cash h3'))
        check(f'{tag}: main figure = real cash in hand (latest count minus expenses logged since)', page.inner_text('#f-cash .fig') == money(hand['total_in_hand']), (page.inner_text('#f-cash .fig'), hand))
        check(f'{tag}: available, car, savings parts', kv.get('Available') == money(hand['available']) and kv.get('Car') == money(hand['car']) and kv.get('Savings') == money(hand['savings']), kv)
        check(f'{tag}: business cash shown apart, labelled hypothetical, = money_cash', (kv.get('Business cash hypothetical') == money(cash)) and 'Not cash in hand' in ctxt and 'Cash at hand' not in page.inner_text('#page'), (kv, ctxt))
        check(f'{tag}: available below 0 is flagged exactly when negative', ('Available is below 0' in ctxt) == (float(hand['available']) < 0), ctxt)
        # 2 today's profit
        today = page.evaluate('todayISO()')
        sn = rest(page, f'/noest_snapshots?date=eq.{today}&select=delivered_net')[0]
        pr = rpc(page, 'profit_by_day', json.dumps({'p_from': today, 'p_to': today}))[0]
        net = float(sn['delivered_net']) - float(pr['money_out'])
        ptxt = page.inner_text('#f-profit')
        check(f'{tag}: profit = delivered after fees - costs (= profit_by_day net)', mil(abs(net)) in ptxt and money(sn['delivered_net']) in ptxt and money(pr['money_out']) in ptxt and abs(net - float(pr['net'])) < 1, (ptxt, net, pr['net']))
        # 3 Noest
        latest = rest(page, '/noest_snapshots?select=uncollected_total,raw&order=date.desc&limit=1')[0]
        pipe = rest(page, '/finance_pipeline?select=*')[0]
        ntxt = page.inner_text('#f-noest')
        check(f'{tag}: Noest shows delivered-not-collected, in transit and the labelled estimate',
              money(latest['uncollected_total']) in ntxt and f"{(latest.get('raw') or {}).get('uncollected_count', ((latest.get('raw') or {}).get('uncollected') or {}).get('count'))} parcels" in ntxt and money(pipe['in_transit_value']) in ntxt and '207 parcels' in ntxt
              and money(pipe['estimated_income']) in ntxt and page.locator('#f-noest .chip.warn', has_text='estimate').count() == 1, ntxt)
        exp_p = math.floor(int(pipe['in_transit_count']) * int(pipe['noest_delivered']) / (int(pipe['noest_delivered']) + int(pipe['noest_returned'])) + 0.5)
        line = page.locator('#f-noest .kv > div').nth(1).locator('dd').inner_text()
        check(f'{tag}: likely-to-arrive line shows ~estimated parcels (round(in transit x rate)) beside the money',
              line == f"~{exp_p} parcels est. · {money(pipe['estimated_income'])}", (line, exp_p))
        # 4 I owe
        rows = rpc(page, 'debts_due')
        thu = [r for r in rows if r['pay_schedule'] in ('weekly', 'biweekly')]; me = [r for r in rows if r['pay_schedule'] == 'month_end']
        other = [r for r in rows if not r['pay_schedule'] and float(r['balance']) != 0]
        lines = page.locator('#f-owe .owe-line')
        heads = [lines.nth(i).locator('.owe-head').inner_text().replace('\n', ' ') for i in range(lines.count())]
        check(f'{tag}: I owe total = all shown debts', money(sum(float(r['balance']) for r in thu + me + other)) == page.inner_text('#f-owe .fig'), page.inner_text('#f-owe .fig'))
        check(f'{tag}: Thursday line: Print, Wail, Jouda with the date and total', heads[0].startswith('Due Thu') and money(sum(float(r['balance']) for r in thu)) in heads[0]
              and all(n in lines.nth(0).inner_text() for n in ['Print', 'Wail', 'Jouda']), heads)
        check(f'{tag}: month-end line: Confirmatrice, Page, Investor with total', heads[1].startswith('Due at month end') and money(sum(float(r['balance']) for r in me)) in heads[1]
              and all(n in lines.nth(1).inner_text() for n in ['Confirmatrice', 'Page', 'Investor']), heads)
        auto = [r for r in rows if r['name'] == 'Autocollant'][0]
        check(f'{tag}: Autocollant listed only because it is owed ({auto["balance"]})', float(auto['balance']) != 0 and 'No set day' in heads[-1] and 'Autocollant' in lines.nth(lines.count() - 1).inner_text())
        # hidden from this screen
        ftxt = page.inner_text('#page')
        check(f'{tag}: no snapshots table, rates, missing-day labels or payouts box', not any(w in ftxt for w in ['Payouts received', 'missing', 'incomplete', 'Rates', 'Delivery rate', 'COD in']), ftxt[:200])
        # stock strip
        items = page.eval_on_selector_all('.strip li', 'l => l.map(x => [x.dataset.key, x.classList.contains("low"), getComputedStyle(x.querySelector("b")).color])')
        stock = {r['key']: (float(r['quantity']), float(r['low_stock_threshold'])) for r in rest(page, '/stock_items?select=key,quantity,low_stock_threshold&key=not.is.null')}
        check(f'{tag}: strip shows boards M/L/XL/XXL, autocollant, scotch', [i[0] for i in items] == ['board_m', 'board_l', 'board_xl', 'board_xxl', 'autocollant', 'scotch'], items)
        check(f'{tag}: strip goes red exactly at or under each alert level', all(low == (stock[k][0] <= stock[k][1]) for k, low, _ in items) and any(low for _, low, _ in items) and any(not low for _, low, _ in items), items)
        reds = {c for _, low, c in items if low}
        check(f'{tag}: low items use the red (magenta) colour', reds == {'rgb(240, 70, 142)'}, reds)
        bad = page.evaluate(OVERFLOW_JS)
        check(f'{tag}: no overflow or wrapping', not bad, bad)
        if tag != 'small' or True:
            page.add_style_tag(content='.toast{display:none!important}')
            page.screenshot(path=f'{SHOTS}/{tag}-finances.png', full_page=True)
        page.click('#f-owe [data-cred]:has-text("Print")'); page.wait_for_selector('#sheet-body .totals')
        check(f'{tag}: tapping a name opens its ledger', 'Print ledger' in page.inner_text('#sheet')); page.click('#sheet-close')
        # keyboard on the tablist
        page.focus('#top-tabs [data-tab="finances"]'); page.keyboard.press('ArrowRight'); page.wait_for_load_state('networkidle')
        check(f'{tag}: arrow key moves to Settings and keeps the pill in sync', page.get_attribute('#top-tabs [data-tab="settings"]', 'aria-selected') == 'true' and page.is_visible('#rates-form'))
        page.click('#top-tabs [data-tab="money"]'); page.wait_for_selector('[data-madd]')
        check(f'{tag}: pills switch tabs (Money) and the hash follows', page.evaluate('location.hash').startswith('#money') and page.get_attribute('#top-tabs [data-tab="money"]', 'aria-selected') == 'true')
        if tag == 'small': page.screenshot(path=f'{SHOTS}/{tag}-nav-money.png')
        check(f'{tag}: no console errors', not errors, errors)
        check(f'{tag}: no request escaped to live', not log['stray'], log['stray'])
        ctx.close()
        if tag == 'small': continue
        # fallbacks: live before the migration (no delivered_net column), and before tonight's snapshot
        for label, fn, want in [('before the migration', lambda r: r.pop('delivered_net', None), 'Waiting for the profit fix'),
                                ('before tonight\'s snapshot', lambda r: r.update(delivered_net=None), 'after tonight')]:
            ctx, page, log, errors = open_fin(None, width, height, tag, opts, b, tweak=snap_tweak(fn))
            ptxt = page.inner_text('#f-profit')
            check(f'{tag}: profit shows "—" with a note {label}, no error', page.inner_text('#f-profit .fig') == '—' and want in ptxt and 'Costs so far today' in ptxt and not errors, (ptxt, errors))
            if label == 'before the migration': page.screenshot(path=f'{SHOTS}/{tag}-profit-fallback.png')
            ctx.close()
        # missing rate or zero counts: the parcel estimate is left out, the money stays
        def pipe_tweak(upd):
            def t(page):
                def h(route):
                    resp = local_fetch(route); body = resp.json()
                    for r in (body if isinstance(body, list) else [body]):
                        if isinstance(r, dict): r.update(upd)
                    route.fulfill(response=resp, body=json.dumps(body))
                page.route(LIVE + '/rest/v1/finance_pipeline*', h)
            return t
        for label, upd, want in [('rate missing', {'noest_delivered': None, 'delivery_rate': None}, None),
                                 ('delivered + returned = 0', {'noest_delivered': 0, 'noest_returned': 0}, None),
                                 ('in transit count missing', {'in_transit_count': None}, None),
                                 ('0 in transit', {'in_transit_count': 0}, '~0 parcels est. · ')]:
            ctx, page, log, errors = open_fin(None, width, height, tag, opts, b, tweak=pipe_tweak(upd))
            line = page.locator('#f-noest .kv > div').nth(1).locator('dd').inner_text()
            ok = (line.startswith(want) if want else 'parcels est.' not in line) and 'm' in line and not errors
            check(f'{tag}: {label}: ' + ('shows ~0 parcels est.' if want else 'no parcel estimate, money still shown') + ', no error', ok, (line, errors))
            ctx.close()
        # uncollected parcel count: raw.uncollected_count, else raw.uncollected.count (16 Dec snapshot shape)
        def raw_shape(page):
            def h(route):
                resp = local_fetch(route); body = resp.json()
                for r in (body if isinstance(body, list) else [body]):
                    if isinstance(r, dict):
                        raw = dict(r.get('raw') or {}); raw.pop('uncollected_count', None); raw['uncollected'] = {'count': 56, 'net': 205160}
                        r['raw'] = raw
                route.fulfill(response=resp, body=json.dumps(body))
            page.route(LIVE + '/rest/v1/noest_snapshots*', h)
        ctx, page, log, errors = open_fin(None, width, height, tag, opts, b, tweak=raw_shape)
        ntxt = page.inner_text('#f-noest')
        check(f'{tag}: uncollected parcels fall back to raw.uncollected.count (56 parcels)', '(56 parcels)' in ntxt and not errors, (ntxt, errors))
        ctx.close()
        # income since the count shows on the cash card and raises available
        def hand_tweak(page):
            def h(route):
                resp = local_fetch(route); body = resp.json()
                for r in (body if isinstance(body, list) else [body]):
                    if isinstance(r, dict):
                        r.update(income_since='30000', noest_collected_since='100000', available=str(float(r['available']) + 130000), total_in_hand=str(float(r['total_in_hand']) + 130000))
                route.fulfill(response=resp, body=json.dumps(body))
            page.route(LIVE + '/rest/v1/cash_in_hand*', h)
        ctx, page, log, errors = open_fin(None, width, height, tag, opts, b, tweak=hand_tweak)
        ctxt = page.inner_text('#f-cash')
        kv = dict(page.eval_on_selector_all('#f-cash .kv > div', 'l => l.map(d => [d.querySelector("dt").textContent.trim(), d.querySelector("dd").textContent.trim()])'))
        check(f'{tag}: income since the count is shown and included in available and total', 'plus 13m income since' in ctxt and kv.get('Available') == money(float(hand['available']) + 130000) and page.inner_text('#f-cash .fig') == money(float(hand['total_in_hand']) + 130000) and not errors, (ctxt, kv))
        ctx.close()
        # Autocollant at 0 is hidden
        def zero_auto(page):
            def h(route):
                resp = local_fetch(route); body = resp.json()
                for r in body:
                    if r['name'] == 'Autocollant': r['balance'] = '0'
                route.fulfill(response=resp, body=json.dumps(body))
            page.route(LIVE + '/rest/v1/rpc/debts_due*', h)
        ctx, page, log, errors = open_fin(None, width, height, tag, opts, b, tweak=zero_auto)
        check(f'{tag}: Autocollant at 0 is hidden', 'Autocollant' not in page.inner_text('#f-owe') and 'Print' in page.inner_text('#f-owe'))
        ctx.close()
    b.close()
print(f'passed {sum(1 for _, ok in results if ok)}/{len(results)}')
