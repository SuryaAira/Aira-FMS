package com.aira.fms.service;

import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.security.SecureRandom;
import java.util.Arrays;
import javax.crypto.Cipher;
import javax.crypto.spec.GCMParameterSpec;
import javax.crypto.spec.SecretKeySpec;
import org.springframework.stereotype.Component;

/** AES-256-GCM. Blob = 12-byte IV || ciphertext+tag. The version id is bound as AAD so blobs cannot be swapped between records. */
@Component
public class CryptoService {
    private final SecureRandom rnd = new SecureRandom();

    public byte[] encrypt(byte[] dek, byte[] plain, String aad) {
        try {
            byte[] iv = new byte[12];
            rnd.nextBytes(iv);
            Cipher c = Cipher.getInstance("AES/GCM/NoPadding");
            c.init(Cipher.ENCRYPT_MODE, new SecretKeySpec(dek, "AES"), new GCMParameterSpec(128, iv));
            c.updateAAD(aad.getBytes(StandardCharsets.UTF_8));
            byte[] ct = c.doFinal(plain);
            return ByteBuffer.allocate(iv.length + ct.length).put(iv).put(ct).array();
        } catch (Exception e) { throw new IllegalStateException("encryption failed", e); }
        finally { Arrays.fill(dek, (byte) 0); }
    }

    public byte[] decrypt(byte[] dek, byte[] blob, String aad) {
        try {
            Cipher c = Cipher.getInstance("AES/GCM/NoPadding");
            c.init(Cipher.DECRYPT_MODE, new SecretKeySpec(dek, "AES"), new GCMParameterSpec(128, Arrays.copyOfRange(blob, 0, 12)));
            c.updateAAD(aad.getBytes(StandardCharsets.UTF_8));
            return c.doFinal(blob, 12, blob.length - 12);
        } catch (Exception e) { throw new IllegalStateException("decryption failed (tampered or wrong key)", e); }
        finally { Arrays.fill(dek, (byte) 0); }
    }
}
