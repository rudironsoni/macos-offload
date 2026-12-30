# Temporary: what does the folder of an image answer whose disk is gone? ask-dead.py FOLDER DEVICE SECONDS
import os,fcntl,errno,sys,time
p,dev=sys.argv[1],sys.argv[2]; end=time.time()+float(sys.argv[3]); last=None; t0=time.time()
def e(f):
    try: f(); return 'ok'
    except OSError as x: return errno.errorcode.get(x.errno,x.errno)
def raw(d,off):
    fd=os.open(d.replace('/dev/disk','/dev/rdisk'),os.O_RDONLY)
    try: b=os.pread(fd,4096,off); assert len(b)==4096
    finally: os.close(fd)
def q():
    fd=os.open(p,os.O_RDONLY|os.O_DIRECTORY)
    try:
        st=os.fstat(fd)
        return (e(lambda:os.utime(fd,ns=(st.st_atime_ns,st.st_mtime_ns))),e(lambda:fcntl.fcntl(fd,51)))
    finally: os.close(fd)
while time.time()<end:
    s=time.time()
    r=[]
    try: r.append(q())
    except OSError as x: r.append(errno.errorcode.get(x.errno))
    r.append(('raw',e(lambda:raw(dev,0)),e(lambda:raw(dev,1<<20))))
    r.append('mounted' if os.path.ismount(p) else 'GONE')
    d=time.time()-s; r=str(r)
    if r!=last or d>1: print(f"  {time.time()-t0:5.1f}s ({d:.2f}s) {r}",flush=True); last=r
    time.sleep(.3)
