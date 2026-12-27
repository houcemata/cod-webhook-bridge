
def mil(v):
    """same as mil() in stock.html: 1m = 10,000 DZD, up to 2 decimals, lowercase m"""
    r = math.floor(float(v or 0) / 100 + 0.5) / 100
    a = abs(r)
    s = f"{a:,.2f}".rstrip('0').rstrip('.')
    return ('−' if r < 0 else '') + s + 'm'

import math
"""Drive the Money tab locally against local PostgREST (fake data from money_seed.sql).
Never touches live Supabase: every request to the live project URL is answered locally or aborted.
Usage: STOCK_JWT_SECRET_FILE=... SHOTS=... python money_check.py"""
import json, os, time
import jwt
from playwright.sync_api import sync_playwright

BASE = os.environ.get('BASE', 'http://127.0.0.1:8099')
REST = os.environ.get('REST', 'http://127.0.0.1:54330')
SECRET = open(os.environ['STOCK_JWT_SECRET_FILE']).read().strip()
SHOTS = os.environ.get('SHOTS', '/tmp/money-shots')
os.makedirs(SHOTS, exist_ok=True)
LIVE = 'https://mpkpehuatqsubohltssi.supabase.co'
ADMIN = {'id': '00000000-0000-0000-0000-00000000a001', 'email': 'admin@test.local'}
results = []
def check(name, cond, detail=''):
    results.append((name, bool(cond)))
    print(('PASS ' if cond else 'FAIL ') + name + (' :: ' + str(detail)[:200] if detail else ''))

def token(user):
    now = int(time.time())
    return jwt.encode({'sub': user['id'], 'email': user['email'], 'role': 'authenticated', 'aud': 'authenticated', 'iat': now, 'exp': now + 3600}, SECRET, algorithm='HS256')

def wire(page, user, log):
    def live(route):
        req = route.request
        path = req.url[len(LIVE):]
        if path.startswith('/auth/v1/token'):
            u = {'id': user['id'], 'email': user['email'], 'aud': 'authenticated', 'role': 'authenticated', 'app_metadata': {}, 'user_metadata': {}, 'created_at': '2026-01-01T00:00:00Z'}
            return route.fulfill(status=200, content_type='application/json', body=json.dumps({'access_token': token(user), 'token_type': 'bearer', 'expires_in': 3600, 'expires_at': int(time.time()) + 3600, 'refresh_token': 'local', 'user': u}))
        if path.startswith('/auth/v1/user'):
            return route.fulfill(status=200, content_type='application/json', body=json.dumps({'id': user['id'], 'email': user['email'], 'aud': 'authenticated', 'role': 'authenticated'}))
        if path.startswith('/auth/v1/logout'):
            return route.fulfill(status=204, body='')
        if path.startswith('/rest/v1/'):
            if req.method == 'POST' and '/rpc/' in path: log['rpc'].append(path.split('?')[0].split('/')[-1])
            headers = {k: v for k, v in req.headers.items() if k.lower() in ('authorization', 'prefer', 'accept', 'content-type', 'content-profile', 'accept-profile')}
            return route.fulfill(response=route.fetch(url=REST + path[len('/rest/v1'):], headers=headers))
        log['stray'].append(req.url); return route.abort()
    page.route(LIVE + '/**', live)
    page.route('**/api/**', lambda route: route.fulfill(status=200, content_type='application/json', body='{"skipped":true}'))

def rest(page, path):
    return page.request.get(REST + path, headers={'Authorization': 'Bearer ' + token(ADMIN)}).json()

OVERFLOW_JS = """() => {
  const bad = [];
  if (document.documentElement.scrollWidth > innerWidth + 1) bad.push('page ' + document.documentElement.scrollWidth);
  for (const el of document.querySelectorAll('#page *, #sheet *, .top *')) {
    const r = el.getBoundingClientRect(); if (!r.width || getComputedStyle(el).position === 'fixed') continue;
    if (el.scrollWidth > el.clientWidth + 1 && !['auto','scroll'].includes(getComputedStyle(el).overflowX) && getComputedStyle(el).overflow !== 'hidden' && el.clientWidth > 0) bad.push((el.className || el.tagName) + ' ' + el.scrollWidth + '>' + el.clientWidth);
  }
  for (const t of document.querySelectorAll('.tabs .tab, .seg button, .fin-card .fig, .strip li b, .owe-head .num, .totals b, .totals span, .day span, .cash .fig')) {
    const rg = document.createRange(); rg.selectNodeContents(t); const tops = new Set([...rg.getClientRects()].map(r => Math.round(r.top)));
    if (t.offsetParent && tops.size > 1) bad.push('wraps: ' + t.textContent.trim().slice(0, 30));
  }
  return bad;
}"""

with sync_playwright() as p:
    b = p.chromium.launch(channel='chrome', headless=True)
    for width, height, tag in [(390, 844, 'mobile'), (360, 780, 'small'), (1280, 900, 'desktop')]:
        ctx = b.new_context(viewport={'width': width, 'height': height}, device_scale_factor=2 if width < 500 else 1, is_mobile=width < 500, has_touch=width < 500, timezone_id='Africa/Algiers')
        page = ctx.new_page()
        log = {'rpc': [], 'stray': []}
        errors = []
        page.on('console', lambda m: errors.append(m.text) if m.type == 'error' else None)
        page.on('pageerror', lambda e: errors.append(str(e)))
        wire(page, ADMIN, log)
        shot = tag != 'small'
        def full(name):
            if not shot: return
            page.add_style_tag(content='.toast{display:none!important}')
            page.screenshot(path=f'{SHOTS}/{tag}-{name}.png', full_page=True)
        def tab(name):
            sel = f'#top-tabs [data-tab="{name}"]'
            page.click(sel); page.wait_for_load_state('networkidle'); page.wait_for_timeout(250)
        def seg(v):
            page.click(f'[data-seg="money"][data-v="{v}"]'); page.wait_for_load_state('networkidle'); page.wait_for_timeout(300)
        def no_overflow(where):
            bad = page.evaluate(OVERFLOW_JS)
            check(f'{tag}: {where} fits without overflow or wrapping', not bad, bad)
        page.goto(BASE + '/stock.html')
        page.fill('#email', ADMIN['email']); page.fill('#password', 'x'); page.click('#login-btn')
        page.wait_for_selector('#week b.num'); page.wait_for_load_state('networkidle')
        check(f'{tag}: overview shows the last-7-days card', 'Spent' in page.inner_text('#week') and 'vs week before' in page.inner_text('#week'))
        no_overflow('overview')
        full('1-overview')
        tab('money'); page.wait_for_selector('#m-cal .day')
        cash = rest(page, '/money_cash')[0]
        fig = page.inner_text('.cash .fig')
        check(f'{tag}: cash card = money_cash balance (in m)', fig == mil(cash['balance']), (fig, cash['balance']))
        check(f'{tag}: calendar has 31 December days', page.locator('#m-cal button.day').count() == 31)
        txt = page.inner_text('.legend')
        check(f'{tag}: legend explains every category', all(k in txt for k in ['usdt', 'mdf', 'carton', 'misc', 'autocollant', 'print payment', 'employees payment', 'investor payment', 'income', 'personal', 'confirmatrice pay', 'investor share']) and 'proposed' not in txt)
        no_overflow('money days')
        full('2-money-days')
        page.click('#m-cal [data-day="2026-12-15"]'); page.wait_for_selector('#sheet-body .li')
        rows = rest(page, '/business_transactions?date=eq.2026-12-15&voided_at=is.null&select=kind,amount')
        net = sum(float(r['amount']) * (1 if r['kind'] == 'income' else -1) for r in rows)
        shown = page.inner_text('#sheet-body .totals div:nth-child(3) b').lstrip('+')
        check(f'{tag}: day sheet net matches the ledger (in m)', shown == mil(net), (shown, net))
        no_overflow('day sheet')
        if shot: page.screenshot(path=f'{SHOTS}/{tag}-3-day-15-dec.png')
        page.click('#sheet-close')
        if tag == 'mobile':
            wail0 = float([x for x in rest(page, '/debt_balances') if x['name'] == 'Wail'][0]['balance'])
            page.click('[data-madd]'); page.wait_for_selector('#ma-cat')
            page.select_option('#ma-cat', 'employees payment')
            check(f'{tag}: employees payment shows the person dropdown', page.is_visible('#ma-person'))
            opts = page.eval_on_selector_all('#ma-person option:not([disabled])', 'o => o.map(x => x.value)')
            check(f'{tag}: person list is exactly the five people', opts == ['confirmatrice', 'page', 'jouda', 'wail', 'zizou'], opts)
            cats = page.eval_on_selector_all('#ma-cat option:not([disabled])', 'o => o.map(x => x.value)')
            check(f'{tag}: category dropdown = 8 + investor payment + personal', cats == ['usdt', 'mdf', 'carton', 'misc', 'autocollant', 'print payment', 'employees payment', 'investor payment', 'income', 'personal'], cats)
            page.select_option('#ma-person', 'wail')
            check(f'{tag}: how-it-counts line follows the person', 'Wail debt' in page.inner_text('#ma-how'))
            page.fill('#ma-amt', '2000')
            page.screenshot(path=f'{SHOTS}/{tag}-4-add-employees-payment.png')
            page.click('#ma-save'); page.wait_for_selector('#sheet', state='hidden'); page.wait_for_load_state('networkidle'); page.wait_for_timeout(400)
            wail1 = float([x for x in rest(page, '/debt_balances') if x['name'] == 'Wail'][0]['balance'])
            cash1 = float(rest(page, '/money_cash')[0]['balance'])
            check(f'{tag}: paying Wail lowers his debt and the cash by 2,000', wail1 == wail0 - 2000 and cash1 == float(cash['balance']) - 2000, (wail0, wail1, cash1))
            page.click('[data-madd]'); page.wait_for_selector('#ma-cat'); page.select_option('#ma-cat', 'usdt'); page.fill('#ma-amt', '1234'); page.fill('#ma-note', 'typo test')
            page.click('#ma-save'); page.wait_for_selector('#sheet', state='hidden'); page.wait_for_load_state('networkidle')
            seg('list'); page.wait_for_selector('#l-rows .li')
            page.click('#l-rows .li:has-text("typo test") [data-void]'); page.wait_for_selector('#vf-reason')
            page.fill('#vf-reason', 'typed wrong'); page.screenshot(path=f'{SHOTS}/{tag}-6-void.png')
            page.click('#vf-save'); page.wait_for_load_state('networkidle'); page.wait_for_timeout(400)
            cash2 = float(rest(page, '/money_cash')[0]['balance'])
            check(f'{tag}: voiding the usdt entry puts the cash back', cash2 == cash1, (cash1, cash2))
            check(f'{tag}: voided entry stays listed with its reason', 'typed wrong' in page.inner_text('#l-rows'))
            # personal: logged, not business cash, comes out of real cash in hand
            seg('days'); page.wait_for_selector('#m-tot')
            out0 = page.inner_text('#m-tot'); cash3 = float(rest(page, '/money_cash')[0]['balance']); hand0 = rest(page, '/cash_in_hand')[0]
            page.click('[data-madd]'); page.wait_for_selector('#ma-cat'); page.select_option('#ma-cat', 'personal')
            check(f'{tag}: personal explains it is not taken from business cash', 'Not taken from business cash' in page.inner_text('#ma-how'), page.inner_text('#ma-how'))
            page.fill('#ma-amt', '20000'); page.fill('#ma-note', 'personal test')
            page.click('#ma-save'); page.wait_for_selector('#sheet', state='hidden'); page.wait_for_load_state('networkidle'); page.wait_for_timeout(400)
            cash4 = float(rest(page, '/money_cash')[0]['balance']); hand1 = rest(page, '/cash_in_hand')[0]
            check(f'{tag}: personal 20,000 leaves business cash unchanged', cash4 == cash3 and page.inner_text('.cash .fig') == mil(cash3), (cash3, cash4))
            check(f'{tag}: personal 20,000 comes out of real cash in hand (available and total)', float(hand1['available']) == float(hand0['available']) - 20000 and float(hand1['total_in_hand']) == float(hand0['total_in_hand']) - 20000, (hand0, hand1))
            check(f'{tag}: personal is not in the month Out total', page.inner_text('#m-tot') == out0, (out0, page.inner_text('#m-tot')))
            check(f'{tag}: Money card is labelled business cash, hypothetical', 'hypothetical' in page.inner_text('.cash .lbl') and 'not real cash in hand' in page.inner_text('.sec-head'), page.inner_text('.cash .lbl'))
            seg('list'); page.wait_for_selector('#l-rows .li')
            prow = page.inner_text('#l-rows .li:has-text("personal test")')
            check(f'{tag}: personal entry is listed, marked not business cash', 'not business cash' in prow, prow)
            full('5b-money-list-personal')
            full('5-money-list')
            no_overflow('money list')
        else:
            seg('list'); page.wait_for_selector('#l-rows .li'); no_overflow('money list'); full('5-money-list')
        seg('budget'); page.wait_for_selector('#bu-form')
        b_txt = page.inner_text('#bu')
        check(f'{tag}: budget shows plan, carry-over, spent, remaining', all(k in b_txt for k in ['Plan', 'Carried over', 'Spent', 'Remaining', 'vs last month']), b_txt[:120])
        no_overflow('budget')
        full('7-budget')
        seg('investor'); page.wait_for_selector('#money .li')
        i_txt = page.inner_text('#money')
        check(f'{tag}: investor shows the December split', '2.97m opening + live 10% since' in i_txt, i_txt[:160])
        no_overflow('investor')
        full('8-investor')
        if tag == 'desktop':
            page.click('[data-madd]'); page.wait_for_selector('#ma-cat'); page.select_option('#ma-cat', 'employees payment'); page.select_option('#ma-person', 'confirmatrice')
            page.screenshot(path=f'{SHOTS}/{tag}-4-add-employees-payment.png'); page.click('#sheet-close')
            tab('finances'); page.wait_for_selector('#f-profit .help')
            check(f'{tag}: finances shows today\'s profit card', 'Delivered after Noest fees' in page.inner_text('#f-profit'))
        check(f'{tag}: no console errors', not errors, errors)
        check(f'{tag}: no request escaped to live', not log['stray'], log['stray'])
        ctx.close()
    b.close()
print(f'passed {sum(1 for _, ok in results if ok)}/{len(results)}')
