#!/usr/bin/env python3
"""検証用サイトのチェック（架空のサイト専用。外部へは検証用サイトの URL にしか接続しない）
  static : PR の CI。FAIL_CI ファイルがあれば失敗（CI 失敗時にマージできないことの検証用）
  smoke  : 公開後の確認。再試行の仕組みは本番の site_check.py（変更案）と同じコード
           故障の注入：リポジトリの _fault.txt または環境変数 FAULT
             transient  … 各URLの1回目だけ 503（再試行で回復するはず）
             conn       … 各URLの1回目だけ 接続失敗（HTTP 0）
             persistent … 常に 503（失敗として扱われるはず）
             down       … 常に 接続失敗（HTTP 0）
             crash      … チェック処理自体が異常終了（結果ファイルなし）
"""
import glob, json, os, re, sys, time, urllib.error, urllib.request

SITE = 'https://dandyland-jp.github.io/ops-rollback-sandbox'
ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))


class Result:
    def __init__(self): self.errors, self.warns, self.oks = [], [], []
    def err(self, m): self.errors.append(m); print('NG  ' + m)
    def warn(self, m): self.warns.append(m); print('!!  ' + m)
    def ok(self, m): self.oks.append(m); print('OK  ' + m)
    def finish(self, out):
        if out: json.dump({'errors': self.errors, 'warnings': self.warns, 'ok': self.oks}, open(out, 'w'), ensure_ascii=False, indent=1)
        print('結果：' + ('失敗' if self.errors else '合格'))
        sys.exit(1 if self.errors else 0)


# ---- ここから本番の変更案（site_check.py）と同じ再試行のコード
RETRY_WAITS = [5, 15, 45]
RETRY_BUDGET = 20
_retry = {'used': 0, 'recovered': []}
_sleep = time.sleep


def _real_fetch_once(url, timeout):
    req = urllib.request.Request(url, headers={'User-Agent': 'sandbox-check/1.0', 'Cache-Control': 'no-cache'})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, r.read()
    except urllib.error.HTTPError as e:
        return e.code, b''
    except Exception as e:
        return 0, str(e).encode()


FAULT = (os.environ.get('FAULT') or (open(os.path.join(ROOT, '_fault.txt')).read() if os.path.exists(os.path.join(ROOT, '_fault.txt')) else '')).strip()
_seen = {}


def _fetch_once(url, timeout):   # 故障の注入（検証用サイトだけ）
    n = _seen[url] = _seen.get(url, 0) + 1
    if FAULT == 'persistent':
        return 503, b''
    if FAULT == 'down':
        return 0, b'connection refused (injected)'
    if FAULT == 'crash':
        raise SystemExit('監視処理の異常終了（注入）')
    if FAULT == 'transient' and n == 1:
        return 503, b''
    if FAULT == 'conn' and n == 1:
        return 0, b'connection refused (injected)'
    return _real_fetch_once(url, timeout)


def fetch(url, timeout=30):
    st, body = _fetch_once(url, timeout)
    tries = [st]
    for wait in RETRY_WAITS:
        if not (st == 0 or st >= 500) or _retry['used'] >= RETRY_BUDGET:
            break
        _retry['used'] += 1
        _sleep(wait)
        st, body = _fetch_once(url, timeout)
        tries.append(st)
    if len(tries) > 1 and st == 200:
        _retry['recovered'].append(f'{url}（{"→".join(str(t) for t in tries)}）')
    return st, body
# ---- ここまで


def pages():
    return sorted(os.path.relpath(p, ROOT) for p in glob.glob(os.path.join(ROOT, '**', 'index.html'), recursive=True) if '/_' not in p)


def static(out):
    R = Result()
    if os.path.exists(os.path.join(ROOT, 'FAIL_CI')):
        R.err('FAIL_CI ファイルがあります（CI 失敗の検証用）')
    for p in pages():
        h = open(os.path.join(ROOT, p), encoding='utf-8').read()
        (R.ok if '<title>' in h else R.err)(f'{p}: title')
    R.finish(out)


def smoke(out):
    R = Result()
    print(f'故障の注入：{FAULT or "なし"}')
    done = {}
    for p in pages():
        url = SITE + '/' + p.replace('index.html', '')
        st, body = fetch(url + '?check=' + str(int(time.time())))
        if st != 200:
            R.err(f'{url}: HTTP {st}'); continue
        live = body.decode('utf-8', 'replace')
        if '<title>' not in live:
            R.err(f'{url}: title がありません')
        for r in re.findall(r'(?:src|href)="([^"#:]+\.(?:css|svg|png|js))"', live):
            a = urllib.parse.urljoin(url, r)
            if a in done: continue
            done[a], _ = fetch(a)
            if done[a] != 200:
                R.err(f'{url}: {r} が読み込めません（HTTP {done[a]}）')
    for m in _retry['recovered']:
        R.warn(f'一時的なエラーから再試行で回復：{m}')
    if _retry['used'] >= RETRY_BUDGET:
        R.warn(f'再試行の上限（{RETRY_BUDGET}回）に達しました')
    if not R.errors:
        R.ok(f'{len(pages())}ページ・ファイル{len(done)}件：HTTP 200')
    R.finish(out)


if __name__ == '__main__':
    import urllib.parse
    a = sys.argv[1:]
    out = a[a.index('--json') + 1] if '--json' in a else None
    {'static': static, 'smoke': smoke}[a[0]](out)
