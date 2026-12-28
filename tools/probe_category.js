// Behaviour probe: icli process has GameUnmute injected (Classes: UIApplication
// filter matched it). Ask AVAudioSession for the muted "Ambient" category and
// read back what category it actually holds.
var AVAudioSession = ObjC.use('AVAudioSession');
var session = AVAudioSession.sharedInstance();
console.log('before=' + session.category());
try {
  var r = session['setCategory:error:']('AVAudioSessionCategoryAmbient', null);
  console.log('setCategory returned ' + r);
} catch (e) {
  console.log('setCategory threw: ' + e);
}
console.log('after=' + session.category());
'ok';
