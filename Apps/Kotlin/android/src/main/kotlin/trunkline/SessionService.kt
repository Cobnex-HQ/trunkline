package trunkline

import android.app.*
import android.content.*
import android.os.IBinder

/** Activity owns the session. The service keeps a user-requested connection alive
 * while multitasking and gives the user a way to explicitly end it. */
class SessionService : Service() {
    override fun onBind(intent: Intent): IBinder? = null
    override fun onStartCommand(intent:Intent?, flags:Int, startId:Int):Int {
        if(intent?.action=="disconnect") {
            sendBroadcast(Intent(packageName+".DISCONNECT").setPackage(packageName))
            stopSelf()
            return START_NOT_STICKY
        }
        getSystemService(NotificationManager::class.java).createNotificationChannel(
            NotificationChannel("session","Connected computer",NotificationManager.IMPORTANCE_LOW))
        val open = PendingIntent.getActivity(this,0,Intent(this,MainActivity::class.java),PendingIntent.FLAG_IMMUTABLE)
        val stop = PendingIntent.getService(this,1,Intent(this,SessionService::class.java).setAction("disconnect"),PendingIntent.FLAG_IMMUTABLE)
        startForeground(21,Notification.Builder(this,"session").setSmallIcon(android.R.drawable.stat_sys_upload_done)
            .setContentTitle("Trunkline session").setContentText("Connected or reconnecting · Tap to return")
            .setContentIntent(open).setOngoing(true).addAction(Notification.Action.Builder(null,"Disconnect",stop).build()).build())
        return START_NOT_STICKY
    }
    override fun onTaskRemoved(rootIntent: Intent?) { stopSelf() }
}
