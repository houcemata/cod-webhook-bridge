"""Drive the stock app locally against local PostgREST. Never touches live Supabase:
every request to the live project URL is answered locally or aborted.
Usage: STOCK_JWT_SECRET_FILE=... SHOTS=... python ui_check.py"""
import json, os, re, time, urllib.parse
import jwt
from playwright.sync_api import sync_playwright

BASE = os.environ.get('BASE', 'http://127.0.0.1:8099')
REST = os.environ.get('REST', 'http://127.0.0.1:54330')
SECRET = open(os.environ['STOCK_JWT_SECRET_FILE']).read().strip()
SHOTS = os.environ.get('SHOTS', '/tmp/stock-shots')
os.makedirs(SHOTS, exist_ok=True)
LIVE = 'https://mpkpehuatqsubohltssi.supabase.co'
ADMIN = {'id': '00000000-0000-0000-0000-00000000a001', 'email': 'admin@test.local'}
OPERATOR = {'id': '00000000-0000-0000-0000-00000000b002', 'email': 'operator@test.local'}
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
            t = token(user)
            u = {'id': user['id'], 'email': user['email'], 'aud': 'authenticated', 'role': 'authenticated', 'app_metadata': {}, 'user_metadata': {}, 'created_at': '2026-01-01T00:00:00Z'}
            return route.fulfill(status=200, content_type='application/json', body=json.dumps({'access_token': t, 'token_type': 'bearer', 'expires_in': 3600, 'expires_at': int(time.time()) + 3600, 'refresh_token': 'local', 'user': u}))
        if path.startswith('/auth/v1/user'):
            return route.fulfill(status=200, content_type='application/json', body=json.dumps({'id': user['id'], 'email': user['email'], 'aud': 'authenticated', 'role': 'authenticated'}))
        if path.startswith('/auth/v1/logout'):
            return route.fulfill(status=204, body='')
        if path.startswith('/rest/v1/'):
            log['rest'] += 1
            if req.method == 'POST' and '/rpc/' in path: log['rpc'].append(path.split('?')[0])
            headers = {k: v for k, v in req.headers.items() if k.lower() in ('authorization', 'prefer', 'accept', 'content-type', 'content-profile', 'accept-profile')}
            resp = route.fetch(url=REST + path[len('/rest/v1'):], headers=headers)
            return route.fulfill(response=resp)
        log['stray'].append(req.url); return route.abort()
    page.route(LIVE + '/**', live)
    def api(route):
        log['api'].append(route.request.url)
        return route.fulfill(status=200, content_type='application/json', body='{"skipped":true}')
    page.route('**/api/**', api)

def rest_get(page, path):
    r = page.request.get(REST + path, headers={'Authorization': 'Bearer ' + token(ADMIN)})
    return r.json()

with sync_playwright() as p:
    b = p.chromium.launch(channel='chrome', headless=True)
    for width, height, tag in [(390, 844, 'mobile'), (1280, 900, 'desktop')]:
        ctx = b.new_context(viewport={'width': width, 'height': height}, device_scale_factor=2 if width < 500 else 1, is_mobile=width < 500, has_touch=width < 500, timezone_id='Africa/Algiers')
        page = ctx.new_page()
        log = {'rest': 0, 'rpc': [], 'stray': [], 'api': []}
        errors = []
        page.on('console', lambda m: errors.append(m.text) if m.type == 'error' else None)
        page.on('pageerror', lambda e: errors.append(str(e)))
        wire(page, ADMIN, log)
        def full(path):
            page.add_style_tag(content='.bottom-nav{position:static!important}')
            page.screenshot(path=path, full_page=True)
        page.goto(BASE + '/stock.html')
        page.wait_for_selector('#login-form')
        page.screenshot(path=f'{SHOTS}/{tag}-0-login.png')
        page.fill('#email', ADMIN['email']); page.fill('#password', 'x'); page.click('#login-btn')
        page.wait_for_selector('.hero .fig'); page.wait_for_load_state('networkidle')
        check(f'{tag}: admin login opens overview', page.is_visible('#app'))
        owed = page.inner_text('.hero .fig.owed')
        check(f'{tag}: hero shows owed total from finance_summary', owed.replace(',', '') == str(round(float(rest_get(page, '/finance_summary')[0]['owed_total']))), owed)
        page.wait_for_selector('#latest .ticket')
        full(f'{SHOTS}/{tag}-1-overview.png')
        def tab(name):
            sel = ('#bottom-tabs' if width < 761 else '#top-tabs') + f' [data-tab="{name}"]'
            page.click(sel); page.wait_for_load_state('networkidle')
        tab('batches'); page.wait_for_selector('#b-list .ticket')
        n_cards = page.locator('#b-list .ticket').count()
        check(f'{tag}: batches tab lists this month', n_cards > 5, n_cards)
        full(f'{SHOTS}/{tag}-2-batches.png')
        page.click('[data-seg="worker"][data-v="jouda"]'); page.wait_for_load_state('networkidle'); page.wait_for_timeout(200)
        j_cards = page.locator('#b-list .ticket').count()
        j_chips = page.locator('#b-list .ticket:has(.chip.incoming:text-is("Jouda"))').count()
        check(f'{tag}: worker filter keeps only Jouda batches', 0 < j_cards < n_cards and j_chips == j_cards, (j_cards, n_cards))
        page.fill('#b-month', '2026-11'); page.dispatch_event('#b-month', 'change'); page.wait_for_load_state('networkidle'); page.wait_for_timeout(200)
        check(f'{tag}: month filter switches month', 'November 2026' in page.inner_text('#page .sec-head'))
        tab('stock'); page.wait_for_selector('#moves table')
        full(f'{SHOTS}/{tag}-3-stock.png')
        for sub in ['debts', 'noest', 'pipeline', 'profit']:
            tab('finances'); page.click(f'[data-seg="fin"][data-v="{sub}"]'); page.wait_for_load_state('networkidle'); page.wait_for_timeout(300)
            full(f'{SHOTS}/{tag}-4-finances-{sub}.png')
            if sub == 'debts':
                page.click('[data-cred]:has-text("Print")'); page.wait_for_selector('#sheet-body .li')
                page.screenshot(path=f'{SHOTS}/{tag}-5-ledger-print.png')
                check(f'{tag}: ledger drill-down lists entries', page.locator('#sheet-body .li').count() > 10)
                page.click('#sheet-close')
            if sub == 'pipeline':
                txt = page.inner_text('#fin')
                check(f'{tag}: pipeline shows the Noest estimate, or says there is no Noest pipeline data yet', ('estimate' in txt and 'delivered out of' in txt and 'Noest snapshot' in txt) or 'No Noest pipeline data yet' in txt, txt[:120])
            if sub == 'profit':
                txt = page.inner_text('#fin')
                check(f'{tag}: profit flags missing days and incomplete total', 'incomplete' in txt and 'no Noest snapshot' in txt and 'no expenses' in txt)
        tab('settings'); page.wait_for_selector('#rates-form')
        full(f'{SHOTS}/{tag}-6-settings.png')
        page.click('.add-btn'); page.wait_for_selector('#ab')
        page.fill('#ab-len', '10'); page.fill('#ab-m', '4'); page.fill('#ab-l', '2'); page.select_option('#ab-ship', 'jouda')
        prev = page.inner_text('#ab-prev')
        check(f'{tag}: batch preview shows server formula', '5,715' in prev and '480' in prev, prev.replace('\n', ' | '))
        full(f'{SHOTS}/{tag}-7-add-batch.png')
        if tag == 'mobile':
            before = len(rest_get(page, '/ws_batches?select=id'))
            page.route(LIVE + '/rest/v1/rpc/record_production_batch', lambda r: (time.sleep(0.6), r.fallback()))
            page.click('#ab-save')
            check('mobile: save button disabled while saving', page.is_disabled('#ab-save'))
            page.wait_for_selector('#toast:has-text("saved")')
            newest = rest_get(page, '/ws_batches?select=*&order=id.desc&limit=1')[0]
            check('mobile: UI batch saved once with server math', len(rest_get(page, '/ws_batches?select=id')) == before + 1 and float(newest['print_debt']) == 5715 and float(newest['wail_debt']) == 180 and float(newest['jouda_debt']) == 480, newest['print_debt'])
            page.click('[data-seg="add"][data-v="payment"]'); page.select_option('#apy-cred', 'Wail'); page.fill('#apy-amt', '1000')
            w0 = float([x for x in rest_get(page, '/debt_balances') if x['name'] == 'Wail'][0]['balance'])
            page.click('#apy-save'); page.wait_for_selector('#toast:has-text("Payment saved")')
            w1 = float([x for x in rest_get(page, '/debt_balances') if x['name'] == 'Wail'][0]['balance'])
            check('mobile: payment form lowers Wail balance by 1000', w0 - w1 == 1000, (w0, w1))
            page.click('[data-seg="add"][data-v="expenses"]'); full(f'{SHOTS}/{tag}-8-add-expenses.png')
            page.click('[data-seg="add"][data-v="purchase"]'); full(f'{SHOTS}/{tag}-9-add-purchase.png')
        check(f'{tag}: no console errors', not errors, errors[:3])
        check(f'{tag}: no request escaped to live', not log['stray'], log['stray'][:3])
        print(f'{tag}: rest calls {log["rest"]}, rpc {sorted(set(log["rpc"]))}, api {len(log["api"])}')
        ctx.close()
    # operator cannot get in
    ctx = b.new_context(viewport={'width': 390, 'height': 844}); page = ctx.new_page(); log = {'rest': 0, 'rpc': [], 'stray': [], 'api': []}
    wire(page, OPERATOR, log); page.goto(BASE + '/stock.html'); page.wait_for_selector('#login-form')
    page.fill('#email', OPERATOR['email']); page.fill('#password', 'x'); page.click('#login-btn')
    page.wait_for_selector('#login-error:has-text("not an admin")')
    check('operator is refused at login', page.is_hidden('#app'))
    ctx.close(); b.close()
print(f'passed {sum(ok for _, ok in results)}/{len(results)}')
