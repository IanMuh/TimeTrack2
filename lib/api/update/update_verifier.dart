/// 更新校验器：SHA-256 比对（清单内嵌值与下载文件）。
///
/// 流程（计划"完整更新系统设计"·管线）：下载完成后比对 [UpdatePlatformArtifact.sha256]
/// 与文件实际哈希；**校验失败删除文件并重下**（[UpdateConfig.redownloadAfterVerificationFailure]
/// 次）——防损坏文件被安装。语义分层：`UpdateDownloader` 只管传输重试，
/// 校验失败的重下由本服务编排。
library;

import 'dart:io' show File, FileSystemException, stderr;

import '../../constants/update_config.dart';
import '../../utils/result.dart';
import '../../viewmodels/update/update_manifest.dart';
import 'update_downloader.dart';

/// 更新校验器。
class UpdateVerifier {
  UpdateVerifier({required this.downloader});

  final UpdateDownloader downloader;

  /// 下载并校验产物；校验通过返回 [UpdateVerifierResult]。
  ///
  /// [onProgress] 透传下载进度。校验失败删除文件重下（最多
  /// [UpdateConfig.redownloadAfterVerificationFailure] 次），仍失败返回可读原因。
  /// **进度重置语义（r22 注明）**：校验失败触发重下时，onProgress 在新一轮下载
  /// 中从 0 重新回调（下载器内部网络重试同样如此）——调用方须感知"下载阶段
  /// 重新开始"（进度条会回退，勿误判"已完成"）；如需精确阶段标识由阶段 3
  /// 编排层维护（本层回调仅携带字节数）。
  Future<AppResult<UpdateVerifierResult>> downloadAndVerify(
    UpdatePlatformArtifact artifact, {
    void Function(int receivedBytes, int? totalBytes)? onProgress,
  }) async {
    // **残留路径收集（r 修复）**：校验失败且删除损坏文件被占用（如杀毒扫描
    // 短暂锁定）时，残留文件若只在当轮记日志，多轮失败会累积占用磁盘（单文件
    // 最大 200MB）；每轮新下载前 best-effort 再清一次上轮残留，循环结束后
    // （含成功路径）统一再清一遍。
    final residuePaths = <String>[];
    for (var attempt = 0; ; attempt++) {
      await _clearResidues(residuePaths);
      final downloaded = await downloader.download(
        artifact.url,
        onProgress: onProgress,
      );
      if (downloaded case AppFailure<DownloadResult> failure) {
        return AppFailure(failure.message);
      }
      final result = downloaded.requireValue();
      // **复用下载时边收边算的 SHA-256（r1）**：免二次读盘（大更新包双倍
      // I/O）。文件读取类异常在下载器已归为写盘失败；此处只比字符串。
      final actual = result.sha256;
      if (actual == artifact.sha256.toLowerCase()) {
        // **落盘一致性确认（r 修复）**：上面比的是**网络字节流**的哈希，
        // 不是落盘内容。写盘环节静默丢字节、或文件在返回后被外部进程/
        // 清理器截断时，仍会判定通过并把残缺文件交给安装器。校验文件仍在
        // 且大小与下载声明一致（代价一次 stat，远小于重算哈希）。
        final file = File(result.filePath);
        final declared = result.totalBytes;
        final statOk = await file.exists() &&
            (declared == null || await file.length() == declared);
        if (!statOk) {
          try {
            await file.delete();
          } on FileSystemException {
            residuePaths.add(result.filePath);
          }
          if (attempt >= UpdateConfig.redownloadAfterVerificationFailure) {
            await _clearResidues(residuePaths);
            return const AppFailure('更新文件写入不完整，请稍后重试');
          }
          continue;
        }
        await _clearResidues(residuePaths);
        return AppSuccess(
          UpdateVerifierResult(
            filePath: result.filePath,
            totalBytes: result.totalBytes,
          ),
        );
      }
      // 校验失败：删除损坏文件，重下（防残留）。
      try {
        await File(result.filePath).delete();
      } on FileSystemException {
        // 删除失败不阻塞重下；记录残留路径（防多次失败累积损坏文件且无从排查），
        // 下一轮下载前与结束时统一再清。
        residuePaths.add(result.filePath);
      }
      if (attempt >= UpdateConfig.redownloadAfterVerificationFailure) {
        await _clearResidues(residuePaths);
        return const AppFailure('更新文件校验失败（SHA-256 不匹配），请稍后重试');
      }
    }
  }

  /// best-effort 清理残留的损坏文件（删除失败静默忽略——不改变主流程结论）。
  ///
  /// **stderr 写自身保护（r14）**：stderr 已关闭/管道断开时 writeln 会再抛
  /// ——包一层防从 downloadAndVerify 逃逸（与下载器一致，保"恒返回 AppResult"）。
  Future<void> _clearResidues(List<String> paths) async {
    if (paths.isEmpty) return;
    // **只移除删除成功的路径**：原实现结尾无条件 paths.clear()——本轮仍被
    // 占用（杀毒/索引服务锁定）的路径就此从列表丢失，后续轮次与结束时的
    // 清理都不会再尝试它，只能靠 stderr 日志人工排查。
    final stillResidual = <String>[];
    for (final path in paths) {
      try {
        await File(path).delete();
      } on FileSystemException {
        stillResidual.add(path);
        try {
          stderr.writeln('[update] 清理残留损坏文件失败（仍残留）：$path');
        } catch (_) {
          // 日志写入失败不影响失败结论。
        }
      }
    }
    paths
      ..clear()
      ..addAll(stillResidual);
  }
}

/// 校验通过的结果。
class UpdateVerifierResult {
  const UpdateVerifierResult({
    required this.filePath,
    required this.totalBytes,
  });

  /// 校验通过的临时文件路径（可安全用于安装）。
  final String filePath;

  final int? totalBytes;
}
