# 从 Caddyfile 里移除已有的闪记同步站点段（从注释行到随后的那个顶层 "}"）。
# deploy.sh 每次写站点段之前先跑它，这样改了站点段的写法后重跑 deploy 就能更新。
# 用法：python3 -I strip-caddy-site.py /etc/caddy/Caddyfile
import re
import sys

p = sys.argv[1]
s = open(p, encoding="utf-8").read()
marker = "# 闪记跨端同步（shanji-sync）"
out = s
while marker in out:
    i = out.index(marker)
    m = re.search(r"^}\s*$", out[i:], re.M)
    j = i + m.end() if m else len(out)
    out = out[:i] + out[j:]
# 删段落留下的空行压回一个；文件以恰好一个换行结束
out = re.sub(r"\n{3,}", "\n\n", out).rstrip("\n") + "\n"
if out != s:
    open(p, "w", encoding="utf-8").write(out)
print("已移除旧的 shanji-sync 站点段" if s != out else "没有旧的站点段")
