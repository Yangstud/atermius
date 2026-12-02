import '../attachments/attachment_file_saver_model.dart';

/// A local folder that receives a remote tree, addressed by the validated
/// remote path segments below it (the first segment is the dragged entry).
///
/// Implementations map each segment to a name that is valid on this device
/// and keep that mapping stable, create nothing outside the folder, and
/// never replace an existing local file.
abstract interface class LocalDownloadTarget {
  /// Creates the folder for [segments]; its parent already exists.
  Future<void> createDirectory(List<String> segments);

  /// Opens a new, exclusively created file for [segments]. The writer is
  /// committed when every byte arrived and aborted (the partial file
  /// removed) otherwise.
  Future<AttachmentStreamingSaveWriter> openFile(List<String> segments);
}
