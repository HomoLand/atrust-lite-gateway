/*
 * Headless Qt5Core-only replacement for libQtSolutions_SingleApplication-head.so.
 *
 * Implements the ABI subset required by headless console binaries using pure
 * POSIX AF_UNIX sockets and fcntl file locks without pulling in Qt5Network,
 * Qt5Widgets, Qt5Gui, OpenGL, X11, or font rendering libraries.
 *
 * License: MIT
 */

#ifndef HEADLESS_SINGLEAPP_HPP
#define HEADLESS_SINGLEAPP_HPP

#include <QCoreApplication>
#include <QFile>
#include <QObject>
#include <QString>

class QSocketNotifier;

namespace QtLP_Private {

class QtLockedFile : public QFile {
public:
    enum LockMode {
        NoLock = 0,
        ReadLock = 1,
        WriteLock = 2
    };

    enum LockScope {
        UserScope = 0,
        SystemScope = 1
    };

    explicit QtLockedFile(LockScope scope = UserScope);
    explicit QtLockedFile(const QString &name, LockScope scope = UserScope);
    ~QtLockedFile() override;

    bool open(QIODevice::OpenMode mode) override;

    bool lock(LockMode mode, bool block = true);
    bool unlock();
    bool isLocked() const;
    LockMode lockMode() const;
    LockScope lockScope() const;

private:
    LockMode m_lock_mode;
    LockScope m_lock_scope;
};

} // namespace QtLP_Private

class QtLocalPeer : public QObject {
    Q_OBJECT

public:
    QtLocalPeer(QObject *parent,
                const QString &appId,
                QtLP_Private::QtLockedFile::LockScope scope = QtLP_Private::QtLockedFile::UserScope,
                const QString &commPath = QString());
    ~QtLocalPeer() override;

    bool isClient();
    bool sendMessage(const QString &message, int timeout);
    QString applicationId() const;
    QString getCommObjPath() const;

Q_SIGNALS:
    void messageReceived(const QString &message);

private Q_SLOTS:
    void receiveConnection();

private:
    QString m_id;
    QString m_socketName;
    QtLP_Private::QtLockedFile m_lockFile;
    int m_serverFd;
    QSocketNotifier *m_notifier;
    QtLP_Private::QtLockedFile::LockScope m_scope;
};

class QtSingleCoreApplication : public QCoreApplication {
    Q_OBJECT

public:
    QtSingleCoreApplication(int &argc, char **argv);
    QtSingleCoreApplication(const QString &id,
                            int &argc,
                            char **argv,
                            QtLP_Private::QtLockedFile::LockScope scope = QtLP_Private::QtLockedFile::UserScope,
                            const QString &commPath = QString());
    ~QtSingleCoreApplication() override;

    bool isRunning();
    bool sendMessage(const QString &message, int timeout = 5000);
    QString id() const;
    QString getCommObjPath();

Q_SIGNALS:
    void messageReceived(const QString &message);

private:
    void sysInit(const QString &appId,
                 QtLP_Private::QtLockedFile::LockScope scope,
                 const QString &commPath);

    QtLocalPeer *peer;
};

#endif // HEADLESS_SINGLEAPP_HPP
