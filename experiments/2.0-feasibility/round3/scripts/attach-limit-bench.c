#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include "sqlite3.h"
static double now(void){struct timespec t;clock_gettime(CLOCK_MONOTONIC,&t);return t.tv_sec*1e9+t.tv_nsec;}
static void ex(sqlite3*db,const char*s){char*e=0;if(sqlite3_exec(db,s,0,0,&e)){fprintf(stderr,"%s: %s\n",s,e);exit(1);}}
int main(int argc,char**argv){
  int attach=atoi(argv[1]); int n=atoi(argv[2]);
  sqlite3*db; sqlite3_open(":memory:",&db);
  ex(db,"create table t(k integer primary key, v); with recursive s(i) as (select 1 union all select i+1 from s where i<100000) insert into t select i, i*7 from s;");
  for(int i=0;i<attach;i++){char b[64];snprintf(b,64,"attach ':memory:' as a%d",i);ex(db,b);}
  sqlite3_stmt*q; sqlite3_prepare_v2(db,"select v from t where k=?1",-1,&q,0);
  sqlite3_stmt*u; sqlite3_prepare_v2(db,"update t set v=v+1 where k=?1",-1,&u,0);
  double t0=now(); long sum=0;
  for(int i=0;i<n;i++){sqlite3_bind_int(q,1,1+(i*7919)%100000); sqlite3_step(q); sum+=sqlite3_column_int(q,0); sqlite3_reset(q);}
  double t1=now();
  ex(db,"begin");
  for(int i=0;i<n;i++){sqlite3_bind_int(u,1,1+(i*7919)%100000); sqlite3_step(u); sqlite3_reset(u);}
  ex(db,"commit");
  double t2=now();
  printf("attach=%d select_ns=%.1f update_ns=%.1f (%ld)\n",attach,(t1-t0)/n,(t2-t1)/n,sum%7);
  return 0;
}
