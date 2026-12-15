"""Pipeline (Finances > Pipeline) checks against local PostgREST. Never touches live Supabase.
Resets the local UI database itself. Usage: STOCK_JWT_SECRET_FILE=... SHOTS=... python pipeline_check.py"""
import json, os, subprocess, time
import jwt
from playwright.sync_api import sync_playwright

BASE = os.environ.get('BASE', 'http://127.0.0.1:8199')
REST = os.environ.get('REST', 'http://127.0.0.1:54350')
SECRET = open(os.environ['STOCK_JWT_SECRET_FILE']).read().strip()
SHOTS = os.environ.get('SHOTS', '/workspace/arco-code/notes/pipeline-shots')
DB = os.environ.get('UIDB', 'arco_pipe_ui')
os.makedirs(SHOTS, exist_ok=True)
LIVE = 'https://mpkpehuatqsubohltssi.supabase.co'
ADMIN = {'id': '00000000-0000-0000-0000-00000000a001', 'email': 'admin@test.local'}
HERE = os.path.dirname(os.path.abspath(__file__))
results = []
def check(name, cond, detail=''):
    results.append((name, bool(cond)))
    print(('PASS ' if cond else 'FAIL ') + name + (' :: ' + str(detail)[:220] if detail else ''))

def sql(stmt):
    subprocess.run(['psql', '-qX', '-v', 'ON_ERROR_STOP=1', '-d', DB, '-c', stmt], check=True, capture_output=True)

def as_admin(call):
    sql("select set_config('request.jwt.claims', json_build_object('sub', '" + ADMIN['id'] + "', 'role', 'authenticated')::text, false); " + call)

def token(user):
    now = int(time.time())
    return jwt.encode({'sub': user['id'], 'email': user['email'], 'role': 'authenticated', 'aud': 'authenticated', 'iat': now, 'exp': now + 3600}, SECRET, algorithm='HS256')

def wire(page, log):
    def live(route):
        req = route.request
        path = req.url[len(LIVE):]
        if path.startswith('/auth/v1/token'):
            u = {'id': ADMIN['id'], 'email': ADMIN['email'], 'aud': 'authenticated', 'role': 'authenticated', 'app_metadata': {}, 'user_metadata': {}, 'created_at': '2026-01-01T00:00:00Z'}
            return route.fulfill(status=200, content_type='application/json', body=json.dumps({'access_token': token(ADMIN), 'token_type': 'bearer', 'expires_in': 3600, 'expires_at': int(time.time()) + 3600, 'refresh_token': 'local', 'user': u}))
        if path.startswith('/auth/v1/user'):
            return route.fulfill(status=200, content_type='application/json', body=json.dumps({'id': ADMIN['id'], 'email': ADMIN['email'], 'aud': 'authenticated', 'role': 'authenticated'}))
        if path.startswith('/rest/v1/'):
            headers = {k: v for k, v in req.headers.items() if k.lower() in ('authorization', 'prefer', 'accept', 'content-type', 'content-profile', 'accept-profile')}
            return route.fulfill(response=route.fetch(url=REST + path[len('/rest/v1'):], headers=headers))
        log['stray'].append(req.url); return route.abort()
    page.route(LIVE + '/**', live)
    page.route('**/api/**', lambda route: route.fulfill(status=200, content_type='application/json', body='{"skipped":true}'))

SNAP = "select public.record_noest_snapshot(p_date => '{d}', p_delivered_count => 800, p_cod_delivered => {cod}, p_uncollected_total => 210000, p_fees => 18000, p_net_to_collect => 190000, p_owed_to_noest => 4200{extra});"

def open_pipeline(b, width, height):
    ctx = b.new_context(viewport={'width': width, 'height': height}, device_scale_factor=2 if width < 500 else 1, is_mobile=width < 500, has_touch=width < 500, timezone_id='Africa/Algiers')
    page = ctx.new_page(); log = {'stray': []}; errors = []
    page.on('console', lambda m: errors.append(m.text) if m.type == 'error' else None)
    page.on('pageerror', lambda e: errors.append(str(e)))
    wire(page, log)
    page.goto(BASE + '/stock.html#finances/pipeline')
    page.fill('#email', ADMIN['email']); page.fill('#password', 'x'); page.click('#login-btn')
    page.wait_for_selector('#fin'); page.wait_for_load_state('networkidle'); page.wait_for_timeout(400)
    return ctx, page, log, errors

def shot(page, name):
    page.add_style_tag(content='.bottom-nav{position:static!important}.toast{display:none!important}')
    page.screenshot(path=f'{SHOTS}/{name}.png', full_page=True)

def overview_estimate(page):
    return page.request.get(REST + '/finance_summary', headers={'Authorization': 'Bearer ' + token(ADMIN)}).json()[0]['pipeline_estimate']

with sync_playwright() as p:
    b = p.chromium.launch(channel='chrome', headless=True)
    sizes = [(390, 844, 'mobile'), (1280, 900, 'desktop')]

    # 1. empty: snapshots exist (seed) but none has pipeline data
    for w, h, tag in sizes:
        ctx, page, log, errors = open_pipeline(b, w, h)
        txt = page.inner_text('#fin')
        check(f'{tag}: empty state says no Noest pipeline data yet', 'No Noest pipeline data yet' in txt, txt)
        check(f'{tag}: empty state shows no CRM stale orders', 'stale' not in txt.lower())
        check(f'{tag}: summary estimate is null while empty', overview_estimate(page) is None, overview_estimate(page))
        shot(page, f'{tag}-1-pipeline-empty')
        check(f'{tag}: empty state, no console errors', not errors, errors)
        check(f'{tag}: no request escaped to live', not log['stray'], log['stray'])
        ctx.close()

    # 2. with data: 14 Dec snapshot has pipeline data, a newer 15 Dec snapshot without it must not hide it
    as_admin(SNAP.format(d='2026-12-14', cod=3300000, extra=", p_in_transit_count => 42, p_in_transit_value => 147000, p_noest_delivered => 318, p_noest_returned => 106"))
    as_admin(SNAP.format(d='2026-12-15', cod=3380000, extra=""))
    for w, h, tag in sizes:
        ctx, page, log, errors = open_pipeline(b, w, h)
        txt = page.inner_text('#fin')
        flat = txt.replace('\n', ' | ')
        check(f'{tag}: in transit value 147,000 from Noest', '147,000' in txt, flat)
        check(f'{tag}: in transit count 42', '42 orders out with Noest' in txt, flat)
        check(f'{tag}: rate 75.0% = 318 of 424', '75.0%' in txt and '318 delivered out of 424 finished parcels (106 returned)' in txt, flat)
        check(f'{tag}: estimate 110,250', '110,250' in txt, flat)
        check(f'{tag}: shows the snapshot date (14 Dec), not the newer snapshot without pipeline data', 'Noest snapshot Mon 14 Dec' in txt, flat)
        check(f'{tag}: shows when the snapshot was recorded', 'recorded' in txt, flat)
        check(f'{tag}: no stale-order line', 'stale' not in txt.lower())
        check(f'{tag}: summary estimate = 110,250', float(overview_estimate(page)) == 110250, overview_estimate(page))
        check(f'{tag}: no horizontal overflow', page.evaluate('document.documentElement.scrollWidth <= innerWidth + 1'))
        shot(page, f'{tag}-2-pipeline-noest')
        check(f'{tag}: with data, no console errors', not errors, errors)
        ctx.close()

    # 3. 0 delivered and 0 returned: no rate, shown as a dash
    as_admin(SNAP.format(d='2026-12-15', cod=3380000, extra=", p_in_transit_count => 5, p_in_transit_value => 20000, p_noest_delivered => 0, p_noest_returned => 0"))
    ctx, page, log, errors = open_pipeline(b, 390, 844)
    txt = page.inner_text('#fin'); flat = txt.replace('\n', ' | ')
    check('mobile: 0/0 shows delivery rate as a dash, not 0%', 'Delivery rate —' in txt and '0.0%' not in txt, flat)
    check('mobile: 0/0 explains there are no finished parcels', 'No finished parcels yet' in txt, flat)
    check('mobile: 0/0 estimate is a dash', '—' in txt, flat)
    shot(page, 'mobile-3-pipeline-zero-rate')
    check('mobile: 0/0, no console errors', not errors, errors)
    ctx.close()
    b.close()
print(f'passed {sum(ok for _, ok in results)}/{len(results)}')
