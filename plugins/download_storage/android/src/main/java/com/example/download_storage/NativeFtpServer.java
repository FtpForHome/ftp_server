package com.example.download_storage;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.Inet4Address;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.NetworkInterface;
import java.net.ServerSocket;
import java.net.Socket;
import java.net.SocketException;
import java.net.SocketTimeoutException;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.text.SimpleDateFormat;
import java.util.ArrayList;
import java.util.Collections;
import java.util.Date;
import java.util.Enumeration;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicBoolean;

final class NativeFtpServer {
    interface Storage {
        Map<String, String> getCredentials() throws Exception;
        List<Map<String, Object>> listDirectory(String path) throws Exception;
        Map<String, Object> stat(String path) throws Exception;
        int startReading(String path, long offset) throws Exception;
        byte[] readChunk(int readerId, int maxBytes) throws Exception;
        void closeReading(int readerId) throws Exception;
        int startWriting(String path, boolean append, long offset) throws Exception;
        void writeChunk(int writerId, byte[] bytes) throws Exception;
        void finishWriting(int writerId) throws Exception;
        void cancelWriting(int writerId) throws Exception;
        void delete(String path) throws Exception;
        void makeDirectory(String path) throws Exception;
        void removeDirectory(String path) throws Exception;
        void rename(String source, String destination) throws Exception;
    }

    interface Listener {
        void onStatus(boolean running, int port, String message);

        default void onFilePublished(String path) {
        }
    }

    static final int PRIMARY_CONTROL_PORT = 2121;
    static final int ALTERNATE_CONTROL_PORT = 2122;
    static final int PASSIVE_PORT_START = 50000;
    static final int PASSIVE_PORT_END = 50020;
    private static final int MAX_CLIENTS = 4;
    private static final int MAX_COMMAND_BYTES = 4096;

    private final Storage storage;
    private final Listener listener;
    private final boolean allowLoopbackForTest;
    private final int controlPortStart;
    private final int controlPortEnd;
    private final int passivePortStart;
    private final int passivePortEnd;
    private final Set<Session> sessions = ConcurrentHashMap.newKeySet();
    private final AtomicBoolean stopped = new AtomicBoolean(true);
    private volatile ServerSocket controlServer;
    private volatile ExecutorService clientExecutor;
    private volatile int activePort;
    private volatile String username;
    private volatile String password;

    NativeFtpServer(Storage storage, Listener listener) {
        this(
                storage,
                listener,
                false,
                PRIMARY_CONTROL_PORT,
                ALTERNATE_CONTROL_PORT,
                PASSIVE_PORT_START,
                PASSIVE_PORT_END
        );
    }

    NativeFtpServer(
            Storage storage,
            Listener listener,
            boolean allowLoopbackForTest,
            int controlPortStart,
            int controlPortEnd,
            int passivePortStart,
            int passivePortEnd
    ) {
        this.storage = storage;
        this.listener = listener;
        this.allowLoopbackForTest = allowLoopbackForTest;
        this.controlPortStart = controlPortStart;
        this.controlPortEnd = controlPortEnd;
        this.passivePortStart = passivePortStart;
        this.passivePortEnd = passivePortEnd;
    }

    synchronized int start() throws Exception {
        if (!stopped.get()) {
            return activePort;
        }
        Map<String, String> credentials = storage.getCredentials();
        username = credentials.get("username");
        password = credentials.get("password");
        if (username == null || username.isEmpty() || password == null || password.isEmpty()) {
            throw new IOException("FTP credentials are unavailable.");
        }

        ServerSocket server = null;
        IOException lastError = null;
        for (int port = controlPortStart; port <= controlPortEnd; port++) {
            try {
                server = new ServerSocket();
                server.setReuseAddress(false);
                server.bind(new InetSocketAddress(InetAddress.getByName("0.0.0.0"), port));
                activePort = server.getLocalPort();
                break;
            } catch (IOException error) {
                lastError = error;
                if (server != null) {
                    try {
                        server.close();
                    } catch (IOException ignored) {
                    }
                }
                server = null;
            }
        }
        if (server == null) {
            throw new IOException("Could not bind FTP ports 2121 or 2122: " + lastError);
        }

        ServerSocket boundServer = server;
        controlServer = boundServer;
        clientExecutor = Executors.newCachedThreadPool();
        stopped.set(false);
        listener.onStatus(true, activePort, "FTP server running on port " + activePort + ".");
        Thread acceptThread = new Thread(
                () -> acceptClients(boundServer),
                "native-ftp-accept"
        );
        acceptThread.setDaemon(true);
        acceptThread.start();
        return activePort;
    }

    synchronized void stop() {
        if (!stopped.compareAndSet(false, true)) {
            return;
        }
        ServerSocket server = controlServer;
        controlServer = null;
        if (server != null) {
            try {
                server.close();
            } catch (IOException ignored) {
            }
        }
        for (Session session : new ArrayList<>(sessions)) {
            session.close();
        }
        ExecutorService executor = clientExecutor;
        clientExecutor = null;
        if (executor != null) {
            executor.shutdownNow();
        }
        activePort = 0;
        username = null;
        password = null;
        listener.onStatus(false, 0, "FTP server stopped.");
    }

    boolean isRunning() {
        return !stopped.get();
    }

    private void acceptClients(ServerSocket server) {
        while (!stopped.get() && controlServer == server) {
            try {
                Socket socket = server.accept();
                if (sessions.size() >= MAX_CLIENTS || !isAllowedClient(socket.getInetAddress())) {
                    socket.close();
                    continue;
                }
                Session session = new Session(socket);
                sessions.add(session);
                ExecutorService executor = clientExecutor;
                if (executor == null) {
                    session.close();
                } else {
                    executor.execute(session::run);
                }
            } catch (SocketException error) {
                if (!stopped.get()) {
                    listener.onStatus(false, activePort, "FTP listener error: " + error);
                    stop();
                }
                return;
            } catch (IOException error) {
                if (!stopped.get()) {
                    listener.onStatus(false, activePort, "FTP listener error: " + error);
                    stop();
                }
                return;
            }
        }
    }

    private boolean isAllowedClient(InetAddress address) {
        return isPrivateLanAddress(address)
                || (allowLoopbackForTest && address.isLoopbackAddress());
    }

    private final class Session {
        private final Socket socket;
        private final AtomicBoolean closed = new AtomicBoolean();
        private ServerSocket passiveServer;
        private String currentPath = "";
        private String pendingUsername;
        private String renameFrom;
        private long restartOffset;
        private boolean authenticated;

        Session(Socket socket) {
            this.socket = socket;
        }

        void run() {
            try {
                socket.setSoTimeout(60_000);
                reply("220 Media FTP service ready");
                InputStream input = socket.getInputStream();
                while (!closed.get()) {
                    String line = readCommand(input);
                    if (line == null) {
                        break;
                    }
                    int separator = line.indexOf(' ');
                    String command = (separator < 0 ? line : line.substring(0, separator))
                            .toUpperCase(Locale.ROOT);
                    String argument = separator < 0
                            ? ""
                            : line.substring(separator + 1).replaceFirst("^\\s+", "");
                    if (command.isEmpty()) {
                        continue;
                    }
                    try {
                        if (handleCommand(command, argument)) {
                            break;
                        }
                    } catch (Exception error) {
                        reply(errorReply(error));
                    }
                }
            } catch (SocketTimeoutException error) {
                tryReply("421 Authentication timed out");
            } catch (IOException ignored) {
            } finally {
                close();
            }
        }

        private String readCommand(InputStream input) throws IOException {
            ByteArrayOutputStream line = new ByteArrayOutputStream();
            boolean sawByte = false;
            while (true) {
                int value = input.read();
                if (value < 0) {
                    return sawByte ? line.toString(StandardCharsets.UTF_8.name()) : null;
                }
                sawByte = true;
                if (value == '\n') {
                    byte[] bytes = line.toByteArray();
                    int length = bytes.length > 0 && bytes[bytes.length - 1] == '\r'
                            ? bytes.length - 1
                            : bytes.length;
                    return new String(bytes, 0, length, StandardCharsets.UTF_8);
                }
                line.write(value);
                if (line.size() > MAX_COMMAND_BYTES) {
                    reply("500 Command line too long");
                    line.reset();
                    while (value != '\n' && value >= 0) {
                        value = input.read();
                    }
                    return "";
                }
            }
        }

        private boolean handleCommand(String command, String argument) throws Exception {
            switch (command) {
                case "QUIT":
                    reply("221 Goodbye");
                    return true;
                case "USER":
                    pendingUsername = argument;
                    authenticated = false;
                    reply("331 Password required");
                    return false;
                case "PASS":
                    if (pendingUsername == null
                            || !constantTimeEquals(pendingUsername, username)
                            || !constantTimeEquals(argument, password)) {
                        reply("530 Login incorrect");
                        return false;
                    }
                    authenticated = true;
                    socket.setSoTimeout(0);
                    reply("230 Login successful");
                    return false;
                case "SYST":
                    reply("215 UNIX Type: L8");
                    return false;
                case "FEAT":
                    reply("211-Features");
                    reply(" UTF8");
                    reply("211 End");
                    return false;
                case "OPTS":
                    reply("UTF8 ON".equalsIgnoreCase(argument)
                            ? "200 UTF8 enabled"
                            : "501 Unsupported option");
                    return false;
                case "NOOP":
                    reply("200 OK");
                    return false;
                case "TYPE":
                    reply("200 Type set");
                    return false;
                case "MODE":
                    reply("S".equalsIgnoreCase(argument)
                            ? "200 Mode set to stream"
                            : "504 Only stream mode is supported");
                    return false;
                case "STRU":
                    reply("F".equalsIgnoreCase(argument)
                            ? "200 Structure set to file"
                            : "504 Only file structure is supported");
                    return false;
                case "AUTH":
                    reply("504 TLS is not supported");
                    return false;
                case "PBSZ":
                case "PROT":
                    reply("503 TLS is not supported");
                    return false;
                case "PORT":
                case "EPRT":
                    reply("502 Active data connections are disabled");
                    return false;
                default:
                    break;
            }
            if (!authenticated) {
                reply("530 Please login with USER and PASS");
                return false;
            }

            switch (command) {
                case "PWD":
                case "XPWD":
                    String path = currentPath.isEmpty() ? "/" : "/" + currentPath;
                    reply("257 \"" + path.replace("\"", "\"\"") + "\" is current directory");
                    break;
                case "CWD":
                case "XCWD":
                    String directory = resolvePath(argument.isEmpty() ? "/" : argument);
                    if (!Boolean.TRUE.equals(storage.stat(directory).get("isDirectory"))) {
                        reply("550 Not a directory");
                    } else {
                        currentPath = directory;
                        reply("250 Directory changed");
                    }
                    break;
                case "CDUP":
                case "XCUP":
                    if (!currentPath.isEmpty()) {
                        int separator = currentPath.lastIndexOf('/');
                        currentPath = separator < 0 ? "" : currentPath.substring(0, separator);
                    }
                    reply("250 Directory changed");
                    break;
                case "PASV":
                    startPassive(false);
                    break;
                case "EPSV":
                    startPassive(true);
                    break;
                case "LIST":
                case "NLST":
                    list(argument, "NLST".equals(command));
                    break;
                case "RETR":
                    retrieve(argument);
                    break;
                case "STOR":
                    store(argument, false);
                    break;
                case "APPE":
                    store(argument, true);
                    break;
                case "SIZE":
                    Map<String, Object> sizeItem = storage.stat(resolvePath(argument));
                    if (Boolean.TRUE.equals(sizeItem.get("isDirectory"))) {
                        reply("550 Not a file");
                    } else {
                        reply("213 " + number(sizeItem.get("size")));
                    }
                    break;
                case "MDTM":
                    Map<String, Object> modifiedItem = storage.stat(resolvePath(argument));
                    SimpleDateFormat timestamp = new SimpleDateFormat("yyyyMMddHHmmss", Locale.ROOT);
                    timestamp.setTimeZone(java.util.TimeZone.getTimeZone("UTC"));
                    reply("213 " + timestamp.format(new Date(number(modifiedItem.get("lastModified")))));
                    break;
                case "DELE":
                    storage.delete(resolvePath(argument));
                    reply("250 File deleted");
                    break;
                case "MKD":
                case "XMKD":
                    String created = resolvePath(argument);
                    storage.makeDirectory(created);
                    reply("257 \"/" + created + "\" created");
                    break;
                case "RMD":
                case "XRMD":
                    storage.removeDirectory(resolvePath(argument));
                    reply("250 Directory removed");
                    break;
                case "RNFR":
                    renameFrom = resolvePath(argument);
                    storage.stat(renameFrom);
                    reply("350 Send RNTO to complete rename");
                    break;
                case "RNTO":
                    if (renameFrom == null) {
                        reply("503 Send RNFR first");
                    } else {
                        String source = renameFrom;
                        renameFrom = null;
                        storage.rename(source, resolvePath(argument));
                        reply("250 Rename successful");
                    }
                    break;
                case "REST":
                    long offset = Long.parseLong(argument);
                    if (offset < 0) {
                        reply("501 Invalid restart offset");
                    } else {
                        restartOffset = offset;
                        reply("350 Restart position accepted");
                    }
                    break;
                case "ABOR":
                    closePassive();
                    reply("226 Abort successful");
                    break;
                case "HELP":
                    reply("214 FTP commands available; AUTH TLS is not supported");
                    break;
                default:
                    reply("502 Command not implemented");
                    break;
            }
            return false;
        }

        private void startPassive(boolean extended) throws IOException {
            closePassive();
            IOException lastError = null;
            for (int port = passivePortStart; port <= passivePortEnd; port++) {
                ServerSocket server = null;
                try {
                    server = new ServerSocket();
                    server.setReuseAddress(false);
                    server.bind(new InetSocketAddress(InetAddress.getByName("0.0.0.0"), port));
                    server.setSoTimeout(30_000);
                    passiveServer = server;
                    int selectedPort = server.getLocalPort();
                    if (extended) {
                        reply("229 Entering Extended Passive Mode (|||" + selectedPort + "|)");
                    } else {
                        InetAddress address = advertisedAddress(socket.getInetAddress());
                        byte[] octets = address.getAddress();
                        reply("227 Entering Passive Mode ("
                                + (octets[0] & 255) + "," + (octets[1] & 255) + ","
                                + (octets[2] & 255) + "," + (octets[3] & 255) + ","
                                + (selectedPort >> 8) + "," + (selectedPort & 255) + ")");
                    }
                    return;
                } catch (IOException error) {
                    lastError = error;
                    if (server != null) {
                        try {
                            server.close();
                        } catch (IOException ignored) {
                        }
                    }
                }
            }
            throw new IOException("Could not open an FTP data port: " + lastError);
        }

        private Socket acceptDataConnection() throws IOException {
            ServerSocket server = passiveServer;
            passiveServer = null;
            if (server == null) {
                throw new IOException("Use PASV or EPSV before transferring data.");
            }
            try {
                Socket data = server.accept();
                InetAddress remote = data.getInetAddress();
                if (!sameAddress(remote, socket.getInetAddress()) || !isAllowedClient(remote)) {
                    data.close();
                    throw new IOException("FTP data connection must come from the control client.");
                }
                return data;
            } catch (SocketTimeoutException error) {
                throw new IOException("Timed out waiting for the FTP data connection.", error);
            } finally {
                server.close();
            }
        }

        private void list(String argument, boolean namesOnly) throws Exception {
            String path = resolvePath(listingPath(argument));
            List<Map<String, Object>> items = storage.listDirectory(path);
            if (passiveServer == null) {
                throw new IOException("Use PASV or EPSV before requesting a directory list.");
            }
            reply("150 Opening data connection for directory listing");
            try (Socket data = acceptDataConnection()) {
                OutputStream output = data.getOutputStream();
                for (Map<String, Object> item : items) {
                    String name = singleLine(String.valueOf(item.get("name")));
                    if (namesOnly) {
                        output.write((name + "\r\n").getBytes(StandardCharsets.UTF_8));
                    } else {
                        boolean directory = Boolean.TRUE.equals(item.get("isDirectory"));
                        long size = number(item.get("size"));
                        String date = listDate(number(item.get("lastModified")));
                        String mode = directory ? "drwxr-xr-x" : "-rw-r--r--";
                        String row = mode + " 1 ftp ftp " + size + " " + date + " " + name + "\r\n";
                        output.write(row.getBytes(StandardCharsets.UTF_8));
                    }
                }
                output.flush();
            }
            reply("226 Directory transfer complete");
        }

        private void retrieve(String argument) throws Exception {
            String path = resolvePath(argument);
            if (Boolean.TRUE.equals(storage.stat(path).get("isDirectory"))) {
                throw new IOException("Cannot retrieve a folder.");
            }
            int readerId = storage.startReading(path, restartOffset);
            restartOffset = 0;
            if (passiveServer == null) {
                storage.closeReading(readerId);
                throw new IOException("Use PASV or EPSV before retrieving a file.");
            }
            try (Socket data = beginDataTransfer()) {
                OutputStream output = data.getOutputStream();
                while (true) {
                    byte[] chunk = storage.readChunk(readerId, 64 * 1024);
                    if (chunk == null || chunk.length == 0) {
                        break;
                    }
                    output.write(chunk);
                }
                output.flush();
            } finally {
                storage.closeReading(readerId);
            }
            reply("226 Transfer complete");
        }

        private void store(String argument, boolean append) throws Exception {
            String path = resolvePath(argument);
            int writerId = storage.startWriting(path, append, restartOffset);
            restartOffset = 0;
            if (passiveServer == null) {
                storage.cancelWriting(writerId);
                throw new IOException("Use PASV or EPSV before storing a file.");
            }
            boolean finished = false;
            try (Socket data = beginDataTransfer()) {
                InputStream input = data.getInputStream();
                byte[] buffer = new byte[64 * 1024];
                int count;
                while ((count = input.read(buffer)) != -1) {
                    byte[] chunk = count == buffer.length
                            ? buffer
                            : java.util.Arrays.copyOf(buffer, count);
                    storage.writeChunk(writerId, chunk);
                }
                storage.finishWriting(writerId);
                finished = true;
            } finally {
                if (!finished) {
                    storage.cancelWriting(writerId);
                }
            }
            listener.onFilePublished(path);
            reply("226 Transfer complete");
        }

        private Socket beginDataTransfer() throws IOException {
            reply("150 Opening binary data connection");
            return acceptDataConnection();
        }

        private String resolvePath(String argument) throws IOException {
            if (argument.indexOf('\\') >= 0) {
                throw new IOException("Invalid FTP path.");
            }
            for (int i = 0; i < argument.length(); i++) {
                char character = argument.charAt(i);
                if (character < 0x20 || character == 0x7f) {
                    throw new IOException("Invalid FTP path.");
                }
            }
            List<String> parts = new ArrayList<>();
            if (!argument.startsWith("/")) {
                Collections.addAll(parts, currentPath.split("/"));
            }
            for (String part : argument.split("/")) {
                if (part.isEmpty() || ".".equals(part)) {
                    continue;
                }
                if ("..".equals(part)) {
                    if (!parts.isEmpty()) {
                        parts.remove(parts.size() - 1);
                    }
                } else {
                    if (part.length() > 255) {
                        throw new IOException("FTP path component is too long.");
                    }
                    parts.add(part);
                }
            }
            parts.removeIf(String::isEmpty);
            return String.join("/", parts);
        }

        private String listingPath(String argument) {
            String trimmed = argument.trim();
            if (trimmed.isEmpty() || "-a".equals(trimmed)
                    || "-l".equals(trimmed) || "-la".equals(trimmed)) {
                return "";
            }

            if (trimmed.startsWith("-")) {
                int separator = trimmed.indexOf(' ');
                return separator < 0 ? "" : trimmed.substring(separator + 1).trim();
            }
            return trimmed;
        }

        private void reply(String message) throws IOException {
            if (closed.get()) {
                return;
            }
            OutputStream output = socket.getOutputStream();
            output.write((message + "\r\n").getBytes(StandardCharsets.UTF_8));
            output.flush();
        }

        private void tryReply(String message) {
            try {
                reply(message);
            } catch (IOException ignored) {
            }
        }

        void close() {
            if (!closed.compareAndSet(false, true)) {
                return;
            }
            closePassive();
            try {
                socket.close();
            } catch (IOException ignored) {
            }
            sessions.remove(this);
        }

        private void closePassive() {
            ServerSocket server = passiveServer;
            passiveServer = null;
            if (server != null) {
                try {
                    server.close();
                } catch (IOException ignored) {
                }
            }
        }
    }

    private static String errorReply(Exception error) {
        String message = error.getMessage();
        if (error instanceof NumberFormatException) {
            return "501 Invalid command argument";
        }
        if (message == null || message.trim().isEmpty()) {
            return "550 FTP operation failed";
        }
        return "550 " + singleLine(message);
    }

    private static String listDate(long timestamp) {
        Date date = new Date(timestamp);
        Date now = new Date();
        long age = now.getTime() - timestamp;
        SimpleDateFormat format = new SimpleDateFormat(
                age > 180L * 24 * 60 * 60 * 1000 ? "MMM dd  yyyy" : "MMM dd HH:mm",
                Locale.ENGLISH
        );
        return format.format(date);
    }

    private static String singleLine(String value) {
        return value.replaceAll("[\\r\\n\\x00-\\x1f\\x7f]", " ");
    }

    private static long number(Object value) {
        return value instanceof Number ? ((Number) value).longValue() : 0;
    }

    private static boolean constantTimeEquals(String first, String second) {
        return MessageDigest.isEqual(
                first.getBytes(StandardCharsets.UTF_8),
                second.getBytes(StandardCharsets.UTF_8)
        );
    }

    private InetAddress advertisedAddress(InetAddress peer) throws IOException {
        if (allowLoopbackForTest && peer.isLoopbackAddress()) {
            return peer;
        }
        List<InetAddress> candidates = new ArrayList<>();
        Enumeration<NetworkInterface> interfaces = NetworkInterface.getNetworkInterfaces();
        while (interfaces != null && interfaces.hasMoreElements()) {
            NetworkInterface network = interfaces.nextElement();
            Enumeration<InetAddress> addresses = network.getInetAddresses();
            while (addresses.hasMoreElements()) {
                InetAddress address = addresses.nextElement();
                if (isPrivateLanAddress(address)) {
                    candidates.add(address);
                    if (sameSubnet(address, peer)) {
                        return address;
                    }
                }
            }
        }
        if (!candidates.isEmpty()) {
            return candidates.get(0);
        }
        throw new IOException("No private IPv4 address is available for FTP.");
    }

    private static boolean isPrivateLanAddress(InetAddress address) {
        if (!(address instanceof Inet4Address)) {
            return false;
        }
        byte[] bytes = address.getAddress();
        int first = bytes[0] & 255;
        int second = bytes[1] & 255;
        return first == 10
                || (first == 192 && second == 168)
                || (first == 172 && second >= 16 && second <= 31);
    }

    private static boolean sameAddress(InetAddress first, InetAddress second) {
        return first instanceof Inet4Address
                && second instanceof Inet4Address
                && first.equals(second);
    }

    private static boolean sameSubnet(InetAddress first, InetAddress second) {
        if (!(first instanceof Inet4Address) || !(second instanceof Inet4Address)) {
            return false;
        }
        byte[] a = first.getAddress();
        byte[] b = second.getAddress();
        return a[0] == b[0] && a[1] == b[1] && a[2] == b[2];
    }
}
