// app.js -- is Skydive installed and running? No Accessibility or Automation
// permission is needed: this only asks the system for the running application
// list. Prints one JSON line: {installed, processes, pid}.
//   osascript -l JavaScript app.js
ObjC.import('AppKit');

function run() {
  var bundle = 'com.openai.sky.dive';
  var url = $.NSWorkspace.sharedWorkspace.URLForApplicationWithBundleIdentifier(bundle);
  var apps = $.NSRunningApplication.runningApplicationsWithBundleIdentifier(bundle);
  var n = apps.count;
  return JSON.stringify({
    installed: !url.isNil(),
    processes: n,
    pid: n === 1 ? apps.objectAtIndex(0).processIdentifier : null
  });
}
