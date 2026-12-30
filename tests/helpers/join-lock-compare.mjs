// Run from a diagnostic-source checkout, against two separate Linux checkouts.
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import {spawn} from 'node:child_process';
import {once} from 'node:events';

const [oldRoot,newRoot,resultRoot] = process.argv.slice(2);
if(!oldRoot||!newRoot||!resultRoot)throw Error('usage: node join-lock-compare.mjs <old-checkout> <new-checkout> <new-result-directory>');
fs.mkdirSync(resultRoot);
const source=fs.readFileSync(new URL('./join-lock-compare.bats',import.meta.url));
for(const root of [oldRoot,newRoot])fs.writeFileSync(path.join(root,'tests/test_join_lock_compare_probe.bats'),source,{flag:'wx'});
console.log(JSON.stringify({logicalCores:os.availableParallelism(),load:os.loadavg(),roundsEach:100,pairedSuites:2,joinsPerSuite:12,extraCpuBurners:0}));
const totals={old:{ok:0,notOk:0},new:{ok:0,notOk:0}};
async function round(label,root,index){
  const dir=path.join(resultRoot,`${label}-${String(index).padStart(3,'0')}`);
  fs.mkdirSync(dir);
  const started=performance.now();
  const child=spawn('bats',['tests/test_join_lock_compare_probe.bats'],{cwd:root,env:{...process.env,AGMSG_JOIN_LOCK_TRACE_DIR:dir},stdio:['ignore','pipe','pipe']});
  const stdout=fs.createWriteStream(path.join(dir,'bats.stdout'));
  const stderr=fs.createWriteStream(path.join(dir,'bats.stderr'));
  child.stdout.pipe(stdout);child.stderr.pipe(stderr);
  const [code,signal]=await once(child,'close');
  await Promise.all([new Promise(resolve=>stdout.closed?resolve():stdout.once('close',resolve)),new Promise(resolve=>stderr.closed?resolve():stderr.once('close',resolve))]);
  const result={label,index,code,signal,seconds:(performance.now()-started)/1000};
  fs.writeFileSync(path.join(dir,'result.json'),JSON.stringify(result)+'\n');
  totals[label][code===0?'ok':'notOk']++;
  console.log(JSON.stringify(result));
}
for(let i=1;i<=100;i++){
  const jobs=i%2?[['old',oldRoot],['new',newRoot]]:[['new',newRoot],['old',oldRoot]];
  await Promise.all(jobs.map(([label,root])=>round(label,root,i)));
}
fs.writeFileSync(path.join(resultRoot,'totals.json'),JSON.stringify(totals,null,2)+'\n');
console.log('TOTALS',JSON.stringify(totals));
process.exitCode=totals.old.notOk||totals.new.notOk?1:0;
