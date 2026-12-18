/*
 * Headless Qt5Core/Qt5Network replacement for libQtSolutions_SingleApplication-head.so.
 *
 * License: MIT
 */

#include "headless_singleapp.hpp"

#include <QAbstractSocket>
#include <QByteArray>
#include <QCryptographicHash>
#include <QDataStream>
#include <QDir>
#include <QElapsedTimer>
#include <QLocalServer>
#include <QLocalSocket>

#include <cerrno>
#include <cstddef>
#include <cstring>
#include <fcntl.h>
#include <unistd.h>

#if defined(__x86_64__)
static_assert(sizeof(QtLP_Private::QtLockedFile) == sizeof(QFile) + 8,
              "QtLockedFile size must match QFile + LockMode + LockScope");
static_assert(sizeof(QtSingleCoreApplication) == sizeof(QCoreApplication) + sizeof(void *),
              "QtSingleCoreApplication size must match QCoreApplication + QtLocalPeer*");
#endif

namespace {

const char kAckToken[4] = {'a', 'c', 'k', '\0'};

QString buildSocketPath(const QString &appId,
                        QtLP_Private::QtLockedFile::LockScope scope,
                        const QString &commPath)
{
    QString baseDir = commPath.isEmpty() ? QDir::tempPath() : commPath;
    if (!baseDir.isEmpty()) {
        QDir().mkpath(baseDir);
    }

    QByteArray digest = QCryptographicHash::hash(appId.toUtf8(), QCryptographicHash::Sha1).toHex();
    QString scopeTag = (scope == QtLP_Private::QtLockedFile::UserScope)
        ? QString::number(static_cast<unsigned long>(::getuid()))
        : QStringLiteral("sys");
    QString leaf = QStringLiteral("qtsingleapp-%1-%2").arg(QString::fromLatin1(digest.left(12)), scopeTag);
    return QDir(baseDir).filePath(leaf);
}

bool writeAll(QLocalSocket &socket, const char *data, qint64 len, int timeoutMs)
{
    qint64 sent = 0;
    QElapsedTimer timer;
    timer.start();
    while (sent < len) {
        qint64 n = socket.write(data + sent, len - sent);
        if (n < 0) {
            return false;
        }
        sent += n;
        int remaining = timeoutMs - static_cast<int>(timer.elapsed());
        if (remaining <= 0) {
            return false;
        }
        if (socket.bytesToWrite() > 0 && !socket.waitForBytesWritten(remaining)) {
            return false;
        }
    }
    return true;
}

bool readAll(QLocalSocket &socket, char *data, qint64 len, int timeoutMs)
{
    qint64 got = 0;
    QElapsedTimer timer;
    timer.start();
    while (got < len) {
        qint64 avail = socket.bytesAvailable();
        if (avail <= 0) {
            int remaining = timeoutMs - static_cast<int>(timer.elapsed());
            if (remaining <= 0 || !socket.waitForReadyRead(remaining)) {
                return false;
            }
            continue;
        }
        qint64 n = socket.read(data + got, len - got);
        if (n <= 0) {
            return false;
        }
        got += n;
    }
    return true;
}

} // namespace

namespace QtLP_Private {

QtLockedFile::QtLockedFile(LockScope scope)
    : QFile(),
      m_lock_mode(NoLock),
      m_lock_scope(scope)
{
}

QtLockedFile::QtLockedFile(const QString &name, LockScope scope)
    : QFile(name),
      m_lock_mode(NoLock),
      m_lock_scope(scope)
{
}

QtLockedFile::~QtLockedFile()
{
    if (isLocked()) {
        unlock();
    }
}

bool QtLockedFile::open(QIODevice::OpenMode mode)
{
    if (!QFile::open(mode)) {
        return false;
    }
    m_lock_mode = NoLock;
    return true;
}

bool QtLockedFile::lock(LockMode mode, bool block)
{
    if (!isOpen()) {
        return false;
    }
    if (mode == NoLock) {
        return unlock();
    }
    if (mode == m_lock_mode) {
        return true;
    }

    int fd = handle();
    if (fd < 0) {
        return false;
    }

    struct flock fl;
    std::memset(&fl, 0, sizeof(fl));
    fl.l_type = (mode == ReadLock) ? F_RDLCK : F_WRLCK;
    fl.l_whence = SEEK_SET;
    fl.l_start = 0;
    fl.l_len = 0;

    int cmd = block ? F_SETLKW : F_SETLK;
    int rc = -1;
    do {
        rc = ::fcntl(fd, cmd, &fl);
    } while (rc == -1 && errno == EINTR && block);

    if (rc == -1) {
        return false;
    }
    m_lock_mode = mode;
    return true;
}

bool QtLockedFile::unlock()
{
    if (!isOpen()) {
        return false;
    }
    if (!isLocked()) {
        return true;
    }

    int fd = handle();
    if (fd < 0) {
        return false;
    }

    struct flock fl;
    std::memset(&fl, 0, sizeof(fl));
    fl.l_type = F_UNLCK;
    fl.l_whence = SEEK_SET;
    fl.l_start = 0;
    fl.l_len = 0;

    int rc = -1;
    do {
        rc = ::fcntl(fd, F_SETLK, &fl);
    } while (rc == -1 && errno == EINTR);

    if (rc == -1) {
        return false;
    }
    m_lock_mode = NoLock;
    return true;
}

bool QtLockedFile::isLocked() const
{
    return m_lock_mode != NoLock;
}

QtLockedFile::LockMode QtLockedFile::lockMode() const
{
    return m_lock_mode;
}

QtLockedFile::LockScope QtLockedFile::lockScope() const
{
    return m_lock_scope;
}

} // namespace QtLP_Private

QtLocalPeer::QtLocalPeer(QObject *parent,
                         const QString &appId,
                         QtLP_Private::QtLockedFile::LockScope scope,
                         const QString &commPath)
    : QObject(parent),
      m_id(appId),
      m_lockFile(scope),
      m_server(new QLocalServer(this))
{
    if (m_id.isEmpty()) {
        m_id = QCoreApplication::applicationFilePath();
    }

    m_socketName = buildSocketPath(m_id, scope, commPath);
    QString lockPath = m_socketName + QStringLiteral("-lockfile");
    m_lockFile.setFileName(lockPath);
    m_lockFile.open(QIODevice::ReadWrite);
}

QtLocalPeer::~QtLocalPeer()
{
    if (m_server && m_server->isListening()) {
        m_server->close();
    }
}

bool QtLocalPeer::isClient()
{
    if (m_lockFile.isLocked()) {
        return false;
    }
    if (!m_lockFile.isOpen() && !m_lockFile.open(QIODevice::ReadWrite)) {
        return true;
    }
    if (!m_lockFile.lock(QtLP_Private::QtLockedFile::WriteLock, false)) {
        return true;
    }

    bool ok = m_server->listen(m_socketName);
    if (!ok && m_server->serverError() == QAbstractSocket::AddressInUseError) {
        QLocalServer::removeServer(m_socketName);
        ok = m_server->listen(m_socketName);
    }
    if (ok) {
        QObject::connect(m_server, &QLocalServer::newConnection,
                         this, &QtLocalPeer::receiveConnection);
    }
    return false;
}

bool QtLocalPeer::sendMessage(const QString &message, int timeout)
{
    if (!isClient()) {
        return false;
    }

    QLocalSocket socket;
    QElapsedTimer timer;
    timer.start();
    const int effectiveTimeout = (timeout < 0) ? 0 : timeout;

    bool connected = false;
    while (!connected) {
        socket.connectToServer(m_socketName);
        int remaining = effectiveTimeout - static_cast<int>(timer.elapsed());
        if (remaining < 0) {
            remaining = 0;
        }
        connected = socket.waitForConnected(remaining);
        if (connected) {
            break;
        }
        if (socket.error() != QLocalSocket::ConnectionRefusedError &&
            socket.error() != QLocalSocket::ServerNotFoundError) {
            return false;
        }
        if (timer.elapsed() >= effectiveTimeout) {
            return false;
        }
        ::usleep(10000);
    }

    QByteArray utf8 = message.toUtf8();
    QByteArray frame;
    frame.reserve(4 + utf8.size());
    QDataStream out(&frame, QIODevice::WriteOnly);
    out.setByteOrder(QDataStream::LittleEndian);
    out << static_cast<qint32>(utf8.size());
    frame.append(utf8);

    int remaining = effectiveTimeout - static_cast<int>(timer.elapsed());
    if (remaining <= 0 || !writeAll(socket, frame.constData(), frame.size(), remaining)) {
        socket.abort();
        return false;
    }

    char ack[sizeof(kAckToken)] = {};
    remaining = effectiveTimeout - static_cast<int>(timer.elapsed());
    bool ackOk = (remaining > 0) &&
                 readAll(socket, ack, static_cast<qint64>(sizeof(ack)), remaining) &&
                 (std::memcmp(ack, kAckToken, sizeof(kAckToken)) == 0);

    socket.disconnectFromServer();
    if (socket.state() != QLocalSocket::UnconnectedState) {
        socket.waitForDisconnected(100);
    }
    return ackOk;
}

QString QtLocalPeer::applicationId() const
{
    return m_id;
}

QString QtLocalPeer::getCommObjPath() const
{
    return m_socketName;
}

void QtLocalPeer::receiveConnection()
{
    while (m_server->hasPendingConnections()) {
        QLocalSocket *socket = m_server->nextPendingConnection();
        if (!socket) {
            continue;
        }

        const int ioTimeoutMs = 1000;
        char lenBuf[4] = {};
        if (readAll(*socket, lenBuf, static_cast<qint64>(sizeof(lenBuf)), ioTimeoutMs)) {
            QDataStream in(QByteArray::fromRawData(lenBuf, sizeof(lenBuf)));
            in.setByteOrder(QDataStream::LittleEndian);
            qint32 payloadLen = 0;
            in >> payloadLen;

            // Cap single IPC message size at 16 MiB to guard against malformed frames.
            if (payloadLen >= 0 && payloadLen <= 16 * 1024 * 1024) {
                QByteArray payload(payloadLen, Qt::Uninitialized);
                if (payloadLen == 0 || readAll(*socket, payload.data(), payloadLen, ioTimeoutMs)) {
                    writeAll(*socket, kAckToken, static_cast<qint64>(sizeof(kAckToken)), ioTimeoutMs);
                    socket->disconnectFromServer();
                    Q_EMIT messageReceived(QString::fromUtf8(payload));
                }
            }
        }
        socket->deleteLater();
    }
}

QtSingleCoreApplication::QtSingleCoreApplication(int &argc, char **argv)
    : QCoreApplication(argc, argv),
      peer(nullptr)
{
    sysInit(QString(), QtLP_Private::QtLockedFile::UserScope, QString());
}

QtSingleCoreApplication::QtSingleCoreApplication(const QString &id,
                                                 int &argc,
                                                 char **argv,
                                                 QtLP_Private::QtLockedFile::LockScope scope,
                                                 const QString &commPath)
    : QCoreApplication(argc, argv),
      peer(nullptr)
{
    sysInit(id, scope, commPath);
}

QtSingleCoreApplication::~QtSingleCoreApplication()
{
}

void QtSingleCoreApplication::sysInit(const QString &appId,
                                      QtLP_Private::QtLockedFile::LockScope scope,
                                      const QString &commPath)
{
    peer = new QtLocalPeer(this, appId, scope, commPath);
    QObject::connect(peer, &QtLocalPeer::messageReceived,
                     this, &QtSingleCoreApplication::messageReceived);
}

bool QtSingleCoreApplication::isRunning()
{
    return peer ? peer->isClient() : false;
}

bool QtSingleCoreApplication::sendMessage(const QString &message, int timeout)
{
    return peer ? peer->sendMessage(message, timeout) : false;
}

QString QtSingleCoreApplication::id() const
{
    return peer ? peer->applicationId() : QString();
}

QString QtSingleCoreApplication::getCommObjPath()
{
    return peer ? peer->getCommObjPath() : QString();
}
