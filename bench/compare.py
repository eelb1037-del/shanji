# compare.py — 并排比较两份基准输出（或两边各跑了几轮：compare.py <旧标签> <旧前缀> <新标签> <新前缀> <轮数>，取各轮中位）
# 用法：compare.py 旧.log 新.log       或       compare.py 改前 /tmp/old-type 改后 /tmp/new-type 3
#   （多轮时文件名是 <前缀>-<轮次>.log，即 bench/ab.sh 留下的样子）
import re, sys, statistics

def load(f):
    out = {}; section = ''; group = ''
    def put(name, text):
        name = re.split(r'[（(]', name)[0]
        name = re.sub(r'(每键|中位)\s*$', '', name).strip(' ：:，')
        m = re.search(r'中位 ([\d.]+)', text) or re.search(r'([\d.]+) ?ms', text)
        if name and m: out[(group or section, name)] = float(m.group(1))
    for l in open(f, encoding='utf8'):
        m = re.match(r'\s*━━━ (.+?)\s*━━━', l)
        if m: section = m.group(1); group = ''; continue
        m = re.match(r'\s*—— (.+?) ——', l)
        if m: group = m.group(1); continue
        m = re.match(r'\s*(\d+ 篇)：(.*)', l)
        if m: group = m.group(1); items = m.group(2).split('｜')
        elif l.strip().startswith('逐个查询') or not l.strip(): continue
        else: items = [l.strip()]
        for item in items:
            if '：' in item or ':' in item: name, rest = re.split(r'[：:]', item, maxsplit=1)
            else: name, rest = re.match(r'\s*(\D*?)([\d.].*)', item.rstrip(), re.S).groups()
            put(name, rest)
    return out

if len(sys.argv) == 3:
    A = [load(sys.argv[1])]; B = [load(sys.argv[2])]; la, lb = sys.argv[1], sys.argv[2]
elif len(sys.argv) == 6:
    la, pa, lb, pb, n = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], int(sys.argv[5])
    A = [load(f'{pa}-{r}.log') for r in range(1, n + 1)]; B = [load(f'{pb}-{r}.log') for r in range(1, n + 1)]
else:
    sys.exit(__doc__)
keys = [k for k in A[0] if all(k in x for x in A + B)]
print(f"{'':<24}{'项目':<22}{la:>9}{lb:>9}{'变化':>8}")
for k in keys:
    a = statistics.median(x[k] for x in A); b = statistics.median(x[k] for x in B)
    mark = '  更快' if b < a * 0.88 and a - b > 0.15 else ('  更慢' if b > a * 1.12 and b - a > 0.15 else '')
    print(f"{k[0][:22]:<24}{k[1][:22]:<24}{a:>7.2f}{b:>9.2f}{(b - a) / a * 100:>+7.0f}%{mark}")
