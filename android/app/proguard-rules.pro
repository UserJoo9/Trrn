# Started by name from other processes (Shizuku user service, app_process as root).
-keep class app.trrn.trrn.CallAudioHelperService { *; }
-keep class app.trrn.trrn.CallAudioMain { *; }
-keep class app.trrn.trrn.CallAudioCapture { *; }
-keep class app.trrn.trrn.ICallAudioHelper { *; }
-keep class app.trrn.trrn.ICallAudioHelper$* { *; }
