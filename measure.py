"""见微：默认仅运行工程内合成写入测试；--closed-panel 才运行应用自身的十分钟测量。"""
import os
from pathlib import Path
import sys
release = Path(__file__).resolve().parent / 'Release'
exe = release / '见微.app/Contents/MacOS/Jianwei'
if sys.argv[1:] == ['--closed-panel']:
    os.execv(exe, [str(exe), '--measure'])
if sys.argv[1:]:
    raise SystemExit('Expected no arguments for isolated synthetic stress test')
os.execv(release / 'check', ['check', '--stress'])
