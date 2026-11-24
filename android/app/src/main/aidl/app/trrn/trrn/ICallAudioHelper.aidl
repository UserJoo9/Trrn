package app.trrn.trrn;

// Runs in a privileged process (Shizuku's shell user service). See CallAudioHelper.kt.
interface ICallAudioHelper {
    // Shizuku calls this transaction code to stop the service.
    void destroy() = 16777114;

    // Connects to the app on 127.0.0.1:port, says the token, then streams the call downlink.
    void start(int port, String token) = 1;

    void stop() = 2;

    // Runs a command as this privileged user and returns its exit code.
    int run(in String[] command) = 3;
}
