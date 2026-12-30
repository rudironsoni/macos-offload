// reads evict FILE...            drop the pages of files from memory
// reads run FILE THREADS SECONDS random 16 KB page touches of a mapped file (what a program start does)
#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
static double now(void){struct timespec t;clock_gettime(CLOCK_MONOTONIC,&t);return t.tv_sec+t.tv_nsec/1e9;}
static char*m;static size_t pages;static double end;static volatile long done;
static void*work(void*a){unsigned s=(unsigned)(long)a*7919+(unsigned)time(0);long n=0;volatile char c;
 while(now()<end){size_t p=(((size_t)rand_r(&s)<<15)^rand_r(&s))%pages;c=m[p*16384];n++;}(void)c;__sync_fetch_and_add(&done,n);return 0;}
int main(int c,char**v){
 if(c>2&&!strcmp(v[1],"evict")){for(int i=2;i<c;i++){int f=open(v[i],O_RDONLY);struct stat s;if(f<0||fstat(f,&s)||!s.st_size)continue;
  char*p=mmap(0,s.st_size,PROT_READ,MAP_SHARED,f,0);if(p!=MAP_FAILED){msync(p,s.st_size,MS_INVALIDATE);munmap(p,s.st_size);}close(f);}return 0;}
 if(c<5)return 64;int f=open(v[2],O_RDONLY);struct stat s;if(f<0||fstat(f,&s)){perror(v[2]);return 1;}
 pages=s.st_size/16384;m=mmap(0,s.st_size,PROT_READ,MAP_PRIVATE,f,0);madvise(m,s.st_size,MADV_RANDOM);
 int t=atoi(v[3]);double d=atof(v[4]),b=now();end=b+d;pthread_t h[64];for(int i=0;i<t;i++)pthread_create(&h[i],0,work,(void*)(long)(i+1));
 for(int i=0;i<t;i++)pthread_join(h[i],0);double e=now()-b;printf("%2d threads: %7.0f pages/s, %6.2f ms each\n",t,done/e,e*1000*t/done);return 0;}
