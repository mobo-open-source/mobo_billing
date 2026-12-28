import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:hugeicons/hugeicons.dart';
import '../services/session_service.dart';
import '../services/odoo_session_manager.dart';
import '../screens/login/add_account_screen.dart';
import '../screens/login/login_screen.dart';
import '../screens/login/totp_page.dart';
import '../theme/app_theme.dart';
import 'dart:convert';
import 'package:cached_network_image/cached_network_image.dart';
import '../widgets/custom_snackbar.dart';
import '../widgets/module_missing_dialog.dart';
import '../providers/auth_provider.dart';

class SwitchAccountWidget extends StatelessWidget {
  const SwitchAccountWidget({super.key});

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final secondary = isDark ? Colors.grey[400]! : Colors.grey[600]!;

    return Consumer<SessionService>(
      builder: (context, sessionService, child) {
        final otherAccounts = sessionService.storedAccounts.where((account) {
          return !_isCurrentAccount(account, sessionService);
        }).toList();
        final accountCount = otherAccounts.length;

        return ExpansionTile(
          // Without these, an expanded ExpansionTile draws divider-coloured
          // lines above and below itself.
          shape: const Border(),
          collapsedShape: const Border(),
          // The chevron turns brand-coloured while the row is open.
          iconColor: AppTheme.primaryColor,
          collapsedIconColor: secondary,
          leading: HugeIcon(
            icon: HugeIcons.strokeRoundedUserSwitch,
            color: secondary,
          ),
          title: Text(
            'Switch Accounts',
            style: TextStyle(
              color: isDark ? Colors.white : Colors.black87,
              fontWeight: FontWeight.w500,
            ),
          ),
          subtitle: Text(
            accountCount > 0
                ? '$accountCount other account${accountCount != 1 ? 's' : ''} available'
                : 'Add multiple accounts to switch quickly',
            style: TextStyle(color: secondary),
          ),
          children: [
            if (accountCount == 0)
              _buildEmptyState(context)
            else
              ...otherAccounts.map(
                (account) =>
                    _buildAccountTile(context, account, sessionService),
              ),
            _buildAddAccountButton(context),
          ],
        );
      },
    );
  }

  bool _isCurrentAccount(
    Map<String, dynamic> account,
    SessionService sessionService,
  ) {
    final current = sessionService.currentSession;
    if (current == null) return false;

    final accountUserId = account['userId']?.toString();
    final currentUserId = current.userId?.toString();
    final accountServerUrl = account['serverUrl']?.toString();
    final currentServerUrl = current.serverUrl?.toString();
    final accountDatabase = account['database']?.toString();
    final currentDatabase = current.database?.toString();
    final accountUserLogin = account['userLogin']?.toString();
    final currentUserLogin = current.userLogin?.toString();

    if (accountUserId != null &&
        accountUserId.isNotEmpty &&
        currentUserId != null &&
        currentUserId.isNotEmpty) {
      final isMatch =
          accountUserId == currentUserId &&
          accountServerUrl == currentServerUrl &&
          accountDatabase == currentDatabase;

      return isMatch;
    }

    final isMatch =
        accountServerUrl == currentServerUrl &&
        accountDatabase == currentDatabase &&
        accountUserLogin == currentUserLogin;

    return isMatch;
  }

  Widget _buildEmptyState(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        children: [
          Container(
            width: 60,
            height: 60,
            decoration: BoxDecoration(
              color: AppTheme.primaryColor.withValues(alpha: 0.1),
              shape: BoxShape.circle,
            ),
            child: const Center(
              child: HugeIcon(
                icon: HugeIcons.strokeRoundedUserAdd01,
                size: 30,
                color: AppTheme.primaryColor,
              ),
            ),
          ),
          const SizedBox(height: 16),
          Text(
            'No Other Accounts',
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w600,
              color: isDark ? Colors.white : Colors.black87,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            'Add multiple accounts to switch between them quickly',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 14,
              color: isDark ? Colors.grey[400] : Colors.grey[600],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildAccountTile(
    BuildContext context,
    Map<String, dynamic> account,
    SessionService sessionService,
  ) {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(AppRadius.md),
        color: isDark ? Colors.grey[800] : Colors.grey[50],
        border: Border.all(
          color: isDark ? Colors.grey[700]! : Colors.grey[200]!,
        ),
      ),
      child: Material(
        type: MaterialType.transparency,
        borderRadius: BorderRadius.circular(12),
        clipBehavior: Clip.antiAlias,
        child: ListTile(
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 16,
            vertical: 8,
          ),
          leading: _buildUserAvatar(account, isDark),
          title: Text(
            account['userName'] ?? account['userLogin'] ?? 'Unknown User',
            style: TextStyle(
              color: isDark ? Colors.white : Colors.black87,
              fontSize: 14,
              fontWeight: FontWeight.w500,
            ),
          ),
          subtitle: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '${account['userLogin']} @ ${account['database']}',
                style: TextStyle(
                  color: isDark ? Colors.grey[400] : Colors.grey[600],
                  fontSize: 12,
                ),
              ),
              if (account['needsReauth']?.toString() == 'true' ||
                  account['password']?.toString().isEmpty == true)
                Row(
                  children: [
                    Icon(
                      Icons.warning_amber_rounded,
                      size: 12,
                      color: Colors.orange[600],
                    ),
                    const SizedBox(width: 4),
                    Text(
                      'Needs re-authentication',
                      style: TextStyle(
                        color: Colors.orange[600],
                        fontSize: 11,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ],
                ),
            ],
          ),
          trailing: PopupMenuButton<String>(
            position: PopupMenuPosition.under,
            icon: Icon(
              Icons.more_vert,
              color: isDark ? Colors.white : Colors.black,
              size: 20,
            ),
            onSelected: (value) async {
              if (value == 'remove') {
                await _confirmRemoveAccount(context, account, sessionService);
              }
            },
            itemBuilder: (context) => [
              PopupMenuItem<String>(
                value: 'remove',
                child: Text(
                  'Remove',
                  style: TextStyle(
                    color: isDark ? Colors.white : Colors.black87,
                  ),
                ),
              ),
            ],
          ),
          onTap: () => _switchAccount(context, account, sessionService),
        ),
      ),
    );
  }

  Widget _buildUserAvatar(Map<String, dynamic> account, bool isDark) {
    final rawServerUrl = account['serverUrl'];
    final serverUrl = rawServerUrl is String ? rawServerUrl : null;
    final userId = account['userId'];
    final rawImage = account['imageBase64'];
    final imageBase64 = rawImage is String ? rawImage : null;

    return Container(
      width: 40,
      height: 40,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: Border.all(
          color: isDark ? Colors.grey[600]! : Colors.grey[300]!,
          width: 2,
        ),
      ),
      child: ClipOval(
        child: _buildAvatarImage(serverUrl, userId, imageBase64, isDark),
      ),
    );
  }

  Widget _buildAvatarImage(
    String? serverUrl,
    dynamic userId,
    String? imageBase64,
    bool isDark,
  ) {
    if (imageBase64 != null && imageBase64.isNotEmpty) {
      try {
        var raw = imageBase64.trim();
        final dataUrlPrefix = RegExp(r'^data:image\/[a-zA-Z0-9.+-]+;base64,');
        raw = raw.replaceFirst(dataUrlPrefix, '');
        final clean = raw.replaceAll(RegExp(r'\s+'), '');
        if (clean.isNotEmpty) {
          final bytes = const Base64Decoder().convert(clean);
          if (_looksLikeImage(bytes)) {
            return Image.memory(bytes, fit: BoxFit.cover);
          }
        }
      } catch (_) {}
    }

    if (serverUrl != null && userId != null) {
      final avatarUrl =
          '$serverUrl/web/image?model=res.users&id=$userId&field=image_128';
      return CachedNetworkImage(
        imageUrl: avatarUrl,
        fit: BoxFit.cover,
        placeholder: (context, url) => _buildDefaultAvatar(isDark),
        errorWidget: (context, url, error) => _buildDefaultAvatar(isDark),
      );
    }

    return _buildDefaultAvatar(isDark);
  }

  bool _looksLikeImage(List<int> bytes) {
    if (bytes.length < 4) return false;
    if (bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47)
      return true;
    if (bytes[0] == 0xFF && bytes[1] == 0xD8) return true;
    if (bytes[0] == 0x47 && bytes[1] == 0x49 && bytes[2] == 0x46) return true;
    if (bytes.length >= 12 &&
        bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x46 &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x45 &&
        bytes[10] == 0x42 &&
        bytes[11] == 0x50)
      return true;
    return false;
  }

  Widget _buildDefaultAvatar(bool isDark) {
    return Container(
      color: isDark ? Colors.grey[800] : Colors.grey[200],
      child: HugeIcon(
        icon: HugeIcons.strokeRoundedUser,
        size: 20,
        color: isDark ? Colors.grey[400] : Colors.grey[600],
      ),
    );
  }

  Widget _buildAddAccountButton(BuildContext context) {
    return Container(
      margin: const EdgeInsets.all(16),
      width: double.infinity,
      height: 48,
      child: ElevatedButton.icon(
        onPressed: () {
          Navigator.push(
            context,
            MaterialPageRoute(builder: (context) => const AddAccountScreen()),
          );
        },
        icon: const HugeIcon(icon: HugeIcons.strokeRoundedUserAdd01, size: 18),
        label: const Text(
          'Add Account',
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
        ),
        style: ElevatedButton.styleFrom(
          backgroundColor: AppTheme.primaryColor,
          foregroundColor: Colors.white,
          padding: const EdgeInsets.symmetric(vertical: 12),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(AppRadius.md),
          ),
          elevation: 0,
          shadowColor: Colors.transparent,
        ),
      ),
    );
  }

  Future<void> _switchAccount(
    BuildContext context,
    Map<String, dynamic> account,
    SessionService sessionService,
  ) async {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final password = await sessionService.getStoredPassword(account);
    final storedSessionId = (account['sessionId'] ?? '').toString();
    final hasStoredSession = storedSessionId.isNotEmpty;

    // A stored session id is what actually re-authenticates the account, so a
    // missing password only forces a fresh login when there is no session to
    // reuse. Requiring both sent 2FA accounts back through the TOTP page even
    // though they were already signed in.
    if ((password == null && !hasStoredSession) ||
        account['needsReauth']?.toString() == 'true') {
      if (context.mounted) {
        Navigator.push(
          context,
          MaterialPageRoute(
            builder: (context) => LoginScreen(
              serverUrl: account['serverUrl'],
              database: account['database'],
            ),
          ),
        );
      }
      return;
    }

    if (context.mounted) {
      showDialog(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => Dialog(
          backgroundColor: isDark ? Colors.grey[900] : Colors.white,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
          ),
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const CircularProgressIndicator(color: AppTheme.primaryColor),
                const SizedBox(height: 16),
                Text(
                  'Switching Account...',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: isDark ? Colors.white : Colors.black87,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    try {
      if (hasStoredSession) {
        // The password is only carried into the session model here; the
        // session cookie is what authenticates, so an account with 2FA and no
        // stored password still switches without a new TOTP code.
        final reused = await OdooSessionManager.loginWithSessionId(
          serverUrl: (account['serverUrl'] ?? '').toString(),
          database: (account['database'] ?? '').toString(),
          userLogin: (account['userLogin'] ?? '').toString(),
          password: password ?? '',
          sessionId: storedSessionId,
        );
        if (reused) {
          final session = await OdooSessionManager.getCurrentSession();
          if (session != null) {
            final authProvider = Provider.of<AuthProvider>(
              context,
              listen: false,
            );

            // The reused session is already current, so — as for a missing
            // module below — sign out rather than leave it in place.
            if (await authProvider.isDatabaseExpired()) {
              await authProvider.logout();
              if (context.mounted) {
                if (Navigator.of(context).canPop()) {
                  Navigator.pop(context);
                }
                showDatabaseExpiredDialog(context);
              }
              return;
            }

            final isBillingInstalled = await authProvider
                .checkRequiredModules();

            if (!isBillingInstalled) {
              await authProvider.logout();
              if (context.mounted) {
                if (Navigator.of(context).canPop()) {
                  Navigator.pop(context);
                }
                showModuleMissingDialog(context);
              }
              return;
            }

            await sessionService.switchToAccount(session);
            return;
          }
        }
      }

      // The stored session is gone or no longer accepted, so the account has
      // to sign in again. A session the server ended is not replaced by a
      // quiet sign-in with the saved password: the user may have logged it
      // out in Odoo on purpose. Without a stored password there is nothing to
      // send either, so both hand over to the login screen. Only an account
      // saved without a session falls back to its password.
      if (hasStoredSession || password == null || password.isEmpty) {
        if (context.mounted && Navigator.of(context).canPop()) {
          Navigator.pop(context);
        }
        if (context.mounted) {
          Navigator.push(
            context,
            MaterialPageRoute(
              builder: (context) => LoginScreen(
                serverUrl: account['serverUrl'],
                database: account['database'],
              ),
            ),
          );
        }
        return;
      }

      final newSession = await OdooSessionManager.authenticate(
        serverUrl: account['serverUrl'],
        database: account['database'],
        username: account['userLogin'],
        password: password,
      );

      if (newSession == null) {
        throw Exception('Authentication failed');
      }

      final authProvider = Provider.of<AuthProvider>(context, listen: false);

      // The new session isn't current yet, so the active account stays
      // signed in; just don't switch to the expired one.
      if (await authProvider.isDatabaseExpired(session: newSession)) {
        if (context.mounted) {
          if (Navigator.of(context).canPop()) {
            Navigator.pop(context);
          }
          showDatabaseExpiredDialog(context);
        }
        return;
      }

      final isBillingInstalled = await authProvider.checkRequiredModules(
        session: newSession,
      );

      if (!isBillingInstalled) {
        await authProvider.logout();
        if (context.mounted) {
          if (Navigator.of(context).canPop()) {
            Navigator.pop(context);
          }
          showModuleMissingDialog(context);
        }
        return;
      }

      await sessionService.switchToAccount(newSession);
    } catch (e) {
      if (context.mounted && Navigator.of(context).canPop()) {
        Navigator.pop(context);
      }
      if (context.mounted) {
        String errorTitle = 'Switch Failed';
        String errorMessage = e.toString();
        final errorLower = errorMessage.toLowerCase();

        if (errorLower.contains('two factor') ||
            errorLower.contains('2fa') ||
            errorLower.contains('totp')) {
          final srv = (account['serverUrl'] ?? '').toString();
          final protocol = srv.startsWith('https') ? 'https://' : 'http://';
          Navigator.push(
            context,
            MaterialPageRoute(
              builder: (context) => TotpPage(
                serverUrl: account['serverUrl'],
                database: account['database'],
                username: account['userLogin'],
                password: password ?? '',
                protocol: protocol,
                isAddingAccount: false,
              ),
            ),
          );
          return;
        }

        if (errorLower.contains('html instead of json') ||
            errorLower.contains('404') ||
            errorLower.contains('socketexception') ||
            errorLower.contains('clientexception') ||
            errorLower.contains('connection refused') ||
            errorLower.contains('failed host lookup') ||
            errorLower.contains('timeout')) {
          errorTitle = 'Connection Error';
          errorMessage =
              'Unable to connect to the server. Please check your internet connection or the server URL.';
        }

        _showErrorDialog(context, errorTitle, errorMessage);
      }

      if (e.toString().toLowerCase().contains('authentication') ||
          e.toString().toLowerCase().contains('password')) {
        Navigator.push(
          context,
          MaterialPageRoute(
            builder: (context) => LoginScreen(
              serverUrl: account['serverUrl'],
              database: account['database'],
            ),
          ),
        );
      }
    }
  }

  void _showErrorDialog(BuildContext context, String title, String message) {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    showDialog(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: isDark ? Colors.grey[900] : Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: Text(
          title,
          style: TextStyle(
            fontWeight: FontWeight.w700,
            fontSize: 18,
            color: isDark ? Colors.white : Colors.black87,
          ),
        ),
        content: Text(
          message,
          style: TextStyle(
            fontSize: 15,
            height: 1.5,
            color: isDark ? Colors.grey[300] : Colors.black87,
          ),
        ),
        actions: [
          Row(
            children: [
              Expanded(
                child: ElevatedButton(
                  onPressed: () => Navigator.pop(dialogContext),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppTheme.primaryColor,
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 20,
                      vertical: 12,
                    ),
                    elevation: isDark ? 0 : 3,
                  ),
                  child: const Text(
                    'Close',
                    style: TextStyle(fontWeight: FontWeight.w600),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Future<void> _confirmRemoveAccount(
    BuildContext context,
    Map<String, dynamic> account,
    SessionService sessionService,
  ) async {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: isDark ? Colors.grey[900] : Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: Text(
          'Remove Account',
          style: TextStyle(color: isDark ? Colors.white : Colors.black87),
        ),
        content: Text(
          'Are you sure you want to remove the account for ${account['userLogin']}?',
          style: TextStyle(color: isDark ? Colors.grey[300] : Colors.black87),
        ),
        actions: [
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  onPressed: () => Navigator.pop(context, false),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: AppTheme.primaryColor,
                    side: BorderSide(color: AppTheme.primaryColor, width: 1.5),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 12,
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                  child: const Text(
                    'Cancel',
                    style: TextStyle(fontWeight: FontWeight.w500),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: ElevatedButton(
                  onPressed: () => Navigator.pop(context, true),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppTheme.primaryColor,
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 20,
                      vertical: 12,
                    ),
                    elevation: isDark ? 0 : 3,
                  ),
                  child: const Text(
                    'Remove',
                    style: TextStyle(fontWeight: FontWeight.w600),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );

    if (confirmed == true) {
      await sessionService.removeStoredAccount(account);
      // Nothing on the device could end its session once it is gone, so it
      // is ended on the server now rather than left live in Odoo's Devices.
      unawaited(
        OdooSessionManager.endServerSession(
          url: (account['serverUrl'] ?? '').toString(),
          sessionId: (account['sessionId'] ?? '').toString(),
        ),
      );
      if (context.mounted) {
        CustomSnackbar.showSuccess(
          context,
          'Account ${account['userLogin']} removed',
        );
      }
    }
  }
}
