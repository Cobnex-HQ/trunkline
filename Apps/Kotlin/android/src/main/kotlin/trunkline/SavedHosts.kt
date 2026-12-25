package trunkline

import android.content.Context
import androidx.core.content.edit
import android.security.keystore.*
import java.security.KeyStore
import java.util.Base64
import javax.crypto.*
import javax.crypto.spec.GCMParameterSpec
import org.json.JSONObject

data class Saved(val name:String,val link:String,val route:String,val password:String)
class SavedHosts(context:Context) {
    private val entries=context.getSharedPreferences("computers",Context.MODE_PRIVATE)
    private val alias="trunkline.computers.v1"
    private val key by lazy {
        val store=KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (store.getKey(alias,null) as? SecretKey) ?: KeyGenerator.getInstance("AES","AndroidKeyStore").apply {
            init(KeyGenParameterSpec.Builder(alias,KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).build())
        }.generateKey()
    }
    fun save(host:Saved) {
        val pin=Pairing.parse(host.link).pin
        val cipher=Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE,key)
        cipher.updateAAD(pin.toByteArray())
        val data=JSONObject().put("name",host.name).put("link",host.link).put("route",host.route)
            .put("pass",host.password).toString().toByteArray()
        entries.edit { putString(pin, Base64.getEncoder().encodeToString(cipher.iv+cipher.doFinal(data))) }
    }
    fun list()=entries.all.mapNotNull { (pin,value) ->
        runCatching {
            val bytes=Base64.getDecoder().decode(value as String)
            val cipher=Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE,key,GCMParameterSpec(128,bytes,0,12))
            cipher.updateAAD(pin.toByteArray())
            val body=JSONObject(cipher.doFinal(bytes,12,bytes.size-12).decodeToString())
            Saved(body.getString("name"),body.getString("link"),body.getString("route"),body.getString("pass"))
        }.getOrNull()
    }.sortedBy { it.name.lowercase() }
    fun forget(host:Saved) = entries.edit { remove(Pairing.parse(host.link).pin) }
}
