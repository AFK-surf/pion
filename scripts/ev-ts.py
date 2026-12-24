# stamps each line of stdin with seconds since start
import sys,time
t=time.time()
for l in sys.stdin.buffer: sys.stdout.write('%8.3f %s'%(time.time()-t,l.decode('utf-8','replace')[:260].rstrip('\n')+'\n'))
