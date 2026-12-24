import os,pty,sys,time,subprocess,resource
# time each line of a program on a pty; print gaps over 0.3 s and the total
exe,args,opt=sys.argv[1],sys.argv[2:],os.environ.get("TSAN_OPTIONS","")
t0=time.time();pid,fd=pty.fork()
if pid==0: os.execv(exe,[exe]+args)
last=t0;buf=b"";g=[]
import threading
def smp():
    # stacks of the program and its children while it prints nothing for 1.2 s
    n=0
    while n<6:
        time.sleep(0.2)
        if time.time()-last>1.2:
            n+=1; now=last
            for p in [str(pid)]+subprocess.run(["pgrep","-P",str(pid)],capture_output=True,text=True).stdout.split()[:2]:
                r=subprocess.run(["sample",p,"1","10","-mayDie"],capture_output=True,text=True).stdout
                i=r.find("Call graph:"); print("[STK] t=%.1f pid %s\n%s"%(time.time()-t0,p,r[i:i+2600]),flush=True)
            while last==now: time.sleep(0.2)
if os.environ.get("EV_STK"): threading.Thread(target=smp,daemon=True).start()
while True:
    try: d=os.read(fd,65536)
    except OSError: break
    if not d: break
    n=time.time();buf+=d
    *ls,buf=buf.split(b"\n")
    for l in ls:
        if n-last>0.3: g.append((round(n-last,2),l.decode(errors='replace').strip()[:110]))
        last=n
_,st,ru=os.wait4(pid,0);n=time.time()
print("[T] %-34s wall %6.2f cpu %6.2f tail %5.2f rc %d %s"%(" ".join(args) or "(main)",n-t0,ru.ru_utime+ru.ru_stime,n-last,st,opt))
for x in g: print("    gap",*x)
