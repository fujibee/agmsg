// Inject the observable read-back failure/restoration boundary, not lock logic.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import childProcess from 'node:child_process';
import {syncBuiltinESMExports} from 'node:module';
import {pathToFileURL} from 'node:url';
const mode=process.argv[2],lock=process.env.L,owner=`${lock}/.owner`;
const read=fs.readFileSync,spawn=childProcess.spawnSync,timer=globalThis.setTimeout;
let misses=0,judgements=0,entered=false;
if(mode==='readback'){
  fs.readFileSync=function(file,...args){
    if(String(file)===owner&&misses===0){
      read.call(this,file,...args);
      fs.renameSync(owner,`${lock}/.judging.fixture`);
      fs.renameSync(`${lock}/.judging.fixture`,owner);
      misses++;
      throw Object.assign(new Error('judge moved marker during read-back'),{code:'ENOENT'});
    }
    return read.call(this,file,...args);
  };
}else{
  fs.mkdirSync(lock);
  fs.writeFileSync(owner,'token other\n');
  globalThis.setTimeout=callback=>{queueMicrotask(callback);return 0;};
  childProcess.spawnSync=function(command,args,options){
    if(args?.[0]?.endsWith('/lock-break-stale.sh')){
      judgements++;
      if(mode==='takeover')fs.writeFileSync(owner,options.env.AGMSG_TAKEOVER_RECORD);
      return {status:1,stdout:'',stderr:''};
    }
    return spawn.call(this,command,args,options);
  };
}
syncBuiltinESMExports();
try{
  const m=await import(pathToFileURL(process.env.M).href);
  const work=()=>m.withTeamConfigLock('lockteam',()=>{entered=true;return 'inside';});
  if(mode==='foreign'){
    await assert.rejects(work(),/timed out acquiring/);
    assert.equal(entered,false);
    assert.equal(read(owner,'utf8'),'token other\n');
    assert.equal(fs.existsSync(`${lock}.holder`),false);
  }else{
    assert.equal(await work(),'inside');
    assert.equal(entered,true);
    assert.equal(fs.existsSync(lock),false);
    assert.equal(fs.existsSync(`${lock}.holder`),false);
    if(mode==='readback')assert.equal(misses,1);
    if(mode==='takeover')assert.equal(judgements,1);
  }
  console.log(JSON.stringify({mode,misses,judgements,entered}));
}finally{
  fs.readFileSync=read;childProcess.spawnSync=spawn;globalThis.setTimeout=timer;
  syncBuiltinESMExports();
}
