#!/usr/bin/env python3
"""Copies the non-system dylibs a Mach-O binary needs into <app>/Contents/Frameworks
and rewrites install names so the app is self-contained.

usage: bundle-dylibs.py <app> <executable-name>
"""
import os, subprocess, sys, shutil

app, exe_name = sys.argv[1], sys.argv[2]
exe = os.path.join(app, "Contents/MacOS", exe_name)
fw = os.path.join(app, "Contents/Frameworks")
os.makedirs(fw, exist_ok=True)

def deps(path):
    out = subprocess.run(["otool", "-L", path], capture_output=True, text=True, check=True).stdout.splitlines()[1:]
    return [l.strip().split(" (")[0] for l in out]

PREFIXES = ["/opt/homebrew/", "/usr/local/"]
if os.environ.get("TERMDECK_RDP_PREFIX"):
    PREFIXES.append(os.environ["TERMDECK_RDP_PREFIX"].rstrip("/") + "/")

def is_external(p):
    return p.startswith(tuple(PREFIXES))

def run(*a):
    subprocess.run(list(a), check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

copied = {}          # real source path -> bundled path
queue = [exe]
done = set()
while queue:
    target = queue.pop()
    if target in done:
        continue
    done.add(target)
    for dep in deps(target):
        if not is_external(dep):
            continue
        real = os.path.realpath(dep)
        name = os.path.basename(real)
        dest = os.path.join(fw, name)
        if real not in copied:
            shutil.copy2(real, dest)
            os.chmod(dest, 0o755)
            copied[real] = dest
            run("install_name_tool", "-id", "@rpath/" + name, dest)
            queue.append(dest)
        run("install_name_tool", "-change", dep, "@rpath/" + name, target)

# rpath for the executable (and nothing else: dylibs refer to each other via @rpath)
rp = subprocess.run(["otool", "-l", exe], capture_output=True, text=True).stdout
if "@executable_path/../Frameworks" not in rp:
    run("install_name_tool", "-add_rpath", "@executable_path/../Frameworks", exe)
# dylibs that reference @rpath siblings find them through the executable's rpath.

# verify
bad = []
for f in [exe] + sorted(os.path.join(fw, n) for n in os.listdir(fw)):
    for d in deps(f):
        if is_external(d):
            bad.append((f, d))
if bad:
    for f, d in bad:
        print("UNRESOLVED:", f, "->", d)
    sys.exit(1)
print("Bundled %d libraries into %s" % (len(copied), fw))
