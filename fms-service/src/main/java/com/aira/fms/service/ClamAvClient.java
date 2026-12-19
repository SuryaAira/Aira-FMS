package com.aira.fms.service;

import com.aira.fms.config.FmsProperties;
import java.io.*;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import org.springframework.stereotype.Component;

/** clamd INSTREAM client. Fail closed: any error means the file is not accepted. */
@Component
public class ClamAvClient {
    private final FmsProperties.Clamav cfg;

    public ClamAvClient(FmsProperties p) { this.cfg = p.clamav(); }

    public record ScanResult(boolean clean, String detail) {}

    public ScanResult scan(byte[] data) {
        try (Socket s = new Socket()) {
            s.connect(new InetSocketAddress(cfg.host(), cfg.port()), 5000);
            s.setSoTimeout(60000);
            OutputStream out = new BufferedOutputStream(s.getOutputStream());
            out.write("zINSTREAM\0".getBytes(StandardCharsets.US_ASCII));
            int off = 0;
            while (off < data.length) {
                int n = Math.min(8192, data.length - off);
                out.write(ByteBuffer.allocate(4).putInt(n).array());
                out.write(data, off, n);
                off += n;
            }
            out.write(new byte[4]);
            out.flush();
            String reply = new String(s.getInputStream().readAllBytes(), StandardCharsets.US_ASCII).replace("\0", "").trim();
            if (reply.endsWith("OK")) return new ScanResult(true, "OK");
            if (reply.endsWith("FOUND")) return new ScanResult(false, reply);
            throw new IllegalStateException("scanner replied: " + reply);
        } catch (IOException e) {
            throw new ScannerUnavailableException(e);
        }
    }

    public static class ScannerUnavailableException extends RuntimeException {
        public ScannerUnavailableException(Throwable c) { super("virus scanner unavailable", c); }
    }
}
