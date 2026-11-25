package com.example.download_storage;

import android.content.Context;
import android.database.Cursor;
import android.net.Uri;
import android.os.Environment;
import android.os.Handler;
import android.os.Looper;
import android.provider.DocumentsContract;
import android.webkit.MimeTypeMap;

import androidx.annotation.NonNull;

import java.io.IOException;
import java.io.OutputStream;
import java.util.HashMap;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicInteger;

import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;

public final class DownloadStoragePlugin implements FlutterPlugin, MethodChannel.MethodCallHandler {
    private static final String CHANNEL = "com.example.ftp_server/download_storage";
    private static final String PREFERENCES = "download_settings";
    private static final String TREE_URI_KEY = "directory_tree_uri";

    private static final class ActiveWriter {
        final Uri treeUri;
        final String parentDocumentId;
        final Uri partUri;
        final String finalName;
        final OutputStream output;

        ActiveWriter(
                Uri treeUri,
                String parentDocumentId,
                Uri partUri,
                String finalName,
                OutputStream output
        ) {
            this.treeUri = treeUri;
            this.parentDocumentId = parentDocumentId;
            this.partUri = partUri;
            this.finalName = finalName;
            this.output = output;
        }
    }

    @FunctionalInterface
    private interface IoOperation {
        Object run() throws Exception;
    }

    private final ExecutorService ioExecutor = Executors.newSingleThreadExecutor();
    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private final AtomicInteger nextWriterId = new AtomicInteger();
    private final Map<Integer, ActiveWriter> writers = new HashMap<>();

    private Context context;
    private MethodChannel channel;

    @Override
    public void onAttachedToEngine(@NonNull FlutterPluginBinding binding) {
        context = binding.getApplicationContext();
        channel = new MethodChannel(binding.getBinaryMessenger(), CHANNEL);
        channel.setMethodCallHandler(this);
    }

    @Override
    public void onMethodCall(@NonNull MethodCall call, @NonNull MethodChannel.Result result) {
        switch (call.method) {
            case "hasSelectedFolder":
                runIo(result, () -> selectedTreeUri() != null);
                break;
            case "getDefaultDirectory":
                runIo(result, () -> {
                    java.io.File directory = context.getExternalFilesDir(
                            Environment.DIRECTORY_MOVIES
                    );
                    if (directory == null) {
                        directory = new java.io.File(context.getFilesDir(), "Movies");
                    }
                    return directory.getAbsolutePath();
                });
                break;
            case "startWriting":
                String fileName = call.argument("fileName");
                if (fileName == null || fileName.trim().isEmpty()) {
                    result.error("invalid_file_name", "A file name is required.", null);
                } else {
                    runIo(result, () -> startWriting(fileName));
                }
                break;
            case "writeChunk":
                Integer writerId = call.argument("writerId");
                byte[] bytes = call.argument("bytes");
                if (writerId == null || bytes == null) {
                    result.error(
                            "invalid_chunk",
                            "A writer ID and byte chunk are required.",
                            null
                    );
                } else {
                    runIo(result, () -> {
                        ActiveWriter writer = writers.get(writerId);
                        if (writer == null) {
                            throw new IOException("The download writer is no longer available.");
                        }
                        writer.output.write(bytes);
                        return null;
                    });
                }
                break;
            case "finishWriting":
                Integer finishWriterId = call.argument("writerId");
                if (finishWriterId == null) {
                    result.error("invalid_writer", "A writer ID is required.", null);
                } else {
                    runIo(result, () -> {
                        finishWriting(finishWriterId);
                        return null;
                    });
                }
                break;
            case "cancelWriting":
                Integer cancelWriterId = call.argument("writerId");
                if (cancelWriterId == null) {
                    result.error("invalid_writer", "A writer ID is required.", null);
                } else {
                    runIo(result, () -> {
                        cancelWriting(cancelWriterId);
                        return null;
                    });
                }
                break;
            default:
                result.notImplemented();
        }
    }

    private void runIo(MethodChannel.Result result, IoOperation operation) {
        ioExecutor.execute(() -> {
            try {
                Object value = operation.run();
                mainHandler.post(() -> result.success(value));
            } catch (Exception error) {
                mainHandler.post(() -> result.error(
                        "download_storage_error",
                        error.getMessage() == null
                                ? "Could not write to the selected folder."
                                : error.getMessage(),
                        null
                ));
            }
        });
    }

    private Uri selectedTreeUri() {
        String value = context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)
                .getString(TREE_URI_KEY, null);
        return value == null ? null : Uri.parse(value);
    }

    private int startWriting(String fileName) throws Exception {
        Uri treeUri = selectedTreeUri();
        if (treeUri == null) {
            throw new IOException("Choose a download folder before starting a download.");
        }

        String parentDocumentId = DocumentsContract.getTreeDocumentId(treeUri);
        Uri parentUri = DocumentsContract.buildDocumentUriUsingTree(
                treeUri,
                parentDocumentId
        );
        String partName = fileName + ".part";
        Uri oldPart = findChild(treeUri, parentDocumentId, partName);
        if (oldPart != null && !DocumentsContract.deleteDocument(context.getContentResolver(), oldPart)) {
            throw new IOException("Could not remove an incomplete download.");
        }

        int extensionIndex = fileName.lastIndexOf('.');
        String extension = extensionIndex < 0 ? "" : fileName.substring(extensionIndex + 1);
        String mimeType = MimeTypeMap.getSingleton()
                .getMimeTypeFromExtension(extension.toLowerCase());
        if (mimeType == null) {
            mimeType = "application/octet-stream";
        }

        Uri partUri = DocumentsContract.createDocument(
                context.getContentResolver(),
                parentUri,
                mimeType,
                partName
        );
        if (partUri == null) {
            throw new IOException("Could not create the temporary download file.");
        }

        OutputStream output = context.getContentResolver().openOutputStream(partUri, "w");
        if (output == null) {
            DocumentsContract.deleteDocument(context.getContentResolver(), partUri);
            throw new IOException("Could not open the temporary download file.");
        }

        int id = nextWriterId.incrementAndGet();
        writers.put(id, new ActiveWriter(
                treeUri,
                parentDocumentId,
                partUri,
                fileName,
                output
        ));
        return id;
    }

    private void finishWriting(int writerId) throws Exception {
        ActiveWriter writer = writers.get(writerId);
        if (writer == null) {
            throw new IOException("The download writer is no longer available.");
        }

        writer.output.flush();
        writer.output.close();

        Uri oldFinal = findChild(writer.treeUri, writer.parentDocumentId, writer.finalName);
        if (oldFinal != null &&
                !DocumentsContract.deleteDocument(context.getContentResolver(), oldFinal)) {
            throw new IOException("Could not replace the existing downloaded file.");
        }

        Uri finalUri = DocumentsContract.renameDocument(
                context.getContentResolver(),
                writer.partUri,
                writer.finalName
        );
        if (finalUri == null) {
            throw new IOException("Could not finalize the downloaded file.");
        }
        writers.remove(writerId);
    }

    private void cancelWriting(int writerId) throws Exception {
        ActiveWriter writer = writers.remove(writerId);
        if (writer == null) {
            return;
        }
        try {
            writer.output.close();
        } finally {
            DocumentsContract.deleteDocument(context.getContentResolver(), writer.partUri);
        }
    }

    private Uri findChild(Uri treeUri, String parentDocumentId, String name) throws Exception {
        Uri childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(
                treeUri,
                parentDocumentId
        );
        String[] projection = {
                DocumentsContract.Document.COLUMN_DOCUMENT_ID,
                DocumentsContract.Document.COLUMN_DISPLAY_NAME
        };
        try (Cursor cursor = context.getContentResolver().query(
                childrenUri,
                projection,
                null,
                null,
                null
        )) {
            if (cursor == null) {
                return null;
            }
            int idColumn = cursor.getColumnIndexOrThrow(
                    DocumentsContract.Document.COLUMN_DOCUMENT_ID
            );
            int nameColumn = cursor.getColumnIndexOrThrow(
                    DocumentsContract.Document.COLUMN_DISPLAY_NAME
            );
            while (cursor.moveToNext()) {
                if (name.equals(cursor.getString(nameColumn))) {
                    return DocumentsContract.buildDocumentUriUsingTree(
                            treeUri,
                            cursor.getString(idColumn)
                    );
                }
            }
        }
        return null;
    }

    @Override
    public void onDetachedFromEngine(@NonNull FlutterPluginBinding binding) {
        channel.setMethodCallHandler(null);
        ioExecutor.execute(() -> {
            for (ActiveWriter writer : writers.values()) {
                try {
                    writer.output.close();
                    DocumentsContract.deleteDocument(
                            context.getContentResolver(),
                            writer.partUri
                    );
                } catch (Exception ignored) {
                }
            }
            writers.clear();
            ioExecutor.shutdown();
        });
    }
}
