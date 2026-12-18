/*
 * Headless Qt5Core-only replacement for libQtSolutions_SingleApplication-head.so.
 *
 * Uses pure POSIX AF_UNIX sockets and fcntl advisory locks so libQt5Network.so.5
 * (and its Kerberos/NSS/TLS transitive dependencies) are never required.
 *
 * License: MIT
 */

#include "headless_singleapp.hpp"

#include <QByteArray>
#include <QCryptographicHash>
#include <QDir>
#include <QElapsedTimer>
#include <QSocketNotifier>
#include <QStringList>

#include <cerrno>
#include <cstddef>
#include <cstring>
#include <fcntl.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

#if defined(__x86_64__)
static_assert(sizeof(QtLP_Private::QtLockedFile) == sizeof(QFile) + 8,
              "QtLockedFile size must match QFile + LockMode + LockScope");
static_assert(sizeof(QtSingleCoreApplication) == sizeof(QCoreApplication) + sizeof(void *),
              "QtSingleCoreApplication size must match QCoreApplication + QtLocalPeer*");
#endif

namespace {

const char kAckToken[4] = {'a', 'c', 'k', '\0'};
const qint32 kMaxFrameBytes = 16 * 1024 * 1024;

inline void encodeLe32(char out[4], qint32 value)
{
    const quint32 u = static_cast<quint32>(value);
    out[0] = static_cast<char>(u & 0xFFu);
    out[1] = static_cast<char>((u >> 8) & 0xFFu);
    out[2] = static_cast<char>((u >> 16) & 0xFFu);
    out[3] = static_cast<char>((u >> 24) & 0xFFu);
}

inline qint32 decodeLe32(const char in[4])
{
    const quint32 u = static_cast<quint32>(static_cast<unsigned char>(in[0])) |
                      (static_cast<quint32>(static_cast<unsigned char>(in[1])) << 8) |
                      (static_cast<quint32>(static_cast<unsigned char>(in[2])) << 16) |
                      (static_cast<quint32>(static_cast<unsigned char>(in[3])) << 24);
    return static_cast<qint32>(u);
}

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

bool fillUnixAddr(const QString &socketPath, struct sockaddr_un &addr, socklen_t &addrLen)
{
    const QByteArray encoded = QFile::encodeName(socketPath);
    if (encoded.isEmpty() || static_cast<size_t>(encoded.size()) >= sizeof(addr.sun_path)) {
        return false;
    }

    std::memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    std::memcpy(addr.sun_path, encoded.constData(), static_cast<size_t>(encoded.size()) + 1);
    addrLen = static_cast<socklen_t>(offsetof(struct sockaddr_un, sun_path) +
                                     static_cast<size_t>(encoded.size()) + 1);
    return true;
}

int pollFd(int fd, short events, int timeoutMs)
{
    QElapsedTimer timer;
    timer.start();

    for (;;) {
        int remaining = timeoutMs - static_cast<int>(timer.elapsed());
        if (remaining < 0) {
            remaining = 0;
        }
        struct pollfd pfd;
        pfd.fd = fd;
        pfd.events = events;
        pfd.revents = 0;

        int rc = ::poll(&pfd, 1, remaining);
        if (rc < 0 && errno == EINTR) {
            if (timer.elapsed() >= timeoutMs) {
                return 0;
            }
            continue;
        }
        return rc;
    }
}

bool writeAllFd(int fd, const char *data, size_t len, int timeoutMs)
{
    size_t sent = 0;
    QElapsedTimer timer;
    timer.start();

    while (sent < len) {
        ssize_t n = ::send(fd, data + sent, len - sent, MSG_NOSIGNAL);
        if (n > 0) {
            sent += static_cast<size_t>(n);
            continue;
        }
        if (n < 0 && errno == EINTR) {
            continue;
        }
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            int remaining = timeoutMs - static_cast<int>(timer.elapsed());
            if (remaining <= 0 || pollFd(fd, POLLOUT, remaining) <= 0) {
                return false;
            }
            continue;
        }
        return false;
    }
    return true;
}

bool readAllFd(int fd, char *data, size_t len, int timeoutMs)
{
    size_t got = 0;
    QElapsedTimer timer;
    timer.start();

    while (got < len) {
        ssize_t n = ::recv(fd, data + got, len - got, 0);
        if (n > 0) {
            got += static_cast<size_t>(n);
            continue;
        }
        if (n == 0) {
            return false;
        }
        if (errno == EINTR) {
            continue;
        }
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            int remaining = timeoutMs - static_cast<int>(timer.elapsed());
            if (remaining <= 0 || pollFd(fd, POLLIN, remaining) <= 0) {
                return false;
            }
            continue;
        }
        return false;
    }
    return true;
}

int listenUnixSocket(const QString &socketPath, QtLP_Private::QtLockedFile::LockScope scope)
{
    struct sockaddr_un addr;
    socklen_t addrLen = 0;
    if (!fillUnixAddr(socketPath, addr, addrLen)) {
        return -1;
    }

    int fd = ::socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0);
    if (fd < 0) {
        return -1;
    }

    if (::bind(fd, reinterpret_cast<const struct sockaddr *>(&addr), addrLen) != 0) {
        if (errno == EADDRINUSE) {
            ::unlink(addr.sun_path);
            if (::bind(fd, reinterpret_cast<const struct sockaddr *>(&addr), addrLen) != 0) {
                ::close(fd);
                return -1;
            }
        } else {
            ::close(fd);
            return -1;
        }
    }

    if (scope == QtLP_Private::QtLockedFile::UserScope) {
        ::chmod(addr.sun_path, 0600);
    }

    if (::listen(fd, 16) != 0) {
        ::close(fd);
        ::unlink(addr.sun_path);
        return -1;
    }

    return fd;
}

int connectUnixSocket(const QString &socketPath, int timeoutMs)
{
    struct sockaddr_un addr;
    socklen_t addrLen = 0;
    if (!fillUnixAddr(socketPath, addr, addrLen)) {
        return -1;
    }

    QElapsedTimer timer;
    timer.start();
    const int effectiveTimeout = (timeoutMs < 0) ? 0 : timeoutMs;

    for (;;) {
        int fd = ::socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0);
        if (fd < 0) {
            return -1;
        }

        int rc = ::connect(fd, reinterpret_cast<const struct sockaddr *>(&addr), addrLen);
        if (rc == 0) {
            return fd;
        }

        int err = errno;
        if (err == EINPROGRESS) {
            int remaining = effectiveTimeout - static_cast<int>(timer.elapsed());
            if (remaining < 0) {
                remaining = 0;
            }
            if (pollFd(fd, POLLOUT, remaining) > 0) {
                int soErr = 0;
                socklen_t soLen = sizeof(soErr);
                if (::getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &soLen) == 0 && soErr == 0) {
                    return fd;
                }
                err = soErr;
            } else {
                ::close(fd);
                return -1;
            }
        }

        ::close(fd);
        if (err != ECONNREFUSED && err != ENOENT && err != EAGAIN) {
            return -1;
        }
        if (timer.elapsed() >= effectiveTimeout) {
            return -1;
        }
        ::usleep(10000);
    }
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
      m_serverFd(-1),
      m_notifier(nullptr),
      m_scope(scope)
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
    if (m_notifier) {
        m_notifier->setEnabled(false);
        delete m_notifier;
        m_notifier = nullptr;
    }
    if (m_serverFd >= 0) {
        ::close(m_serverFd);
        m_serverFd = -1;
        const QByteArray encoded = QFile::encodeName(m_socketName);
        if (!encoded.isEmpty()) {
            ::unlink(encoded.constData());
        }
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

    m_serverFd = listenUnixSocket(m_socketName, m_scope);
    if (m_serverFd >= 0) {
        m_notifier = new QSocketNotifier(m_serverFd, QSocketNotifier::Read, this);
        QObject::connect(m_notifier, SIGNAL(activated(int)),
                         this, SLOT(receiveConnection()));
    }
    return false;
}

bool QtLocalPeer::sendMessage(const QString &message, int timeout)
{
    if (!isClient()) {
        return false;
    }

    QElapsedTimer timer;
    timer.start();
    const int effectiveTimeout = (timeout < 0) ? 0 : timeout;

    int fd = connectUnixSocket(m_socketName, effectiveTimeout);
    if (fd < 0) {
        return false;
    }

    const QByteArray utf8 = message.toUtf8();
    if (utf8.size() > kMaxFrameBytes) {
        ::close(fd);
        return false;
    }

    QByteArray frame(4 + utf8.size(), Qt::Uninitialized);
    encodeLe32(frame.data(), static_cast<qint32>(utf8.size()));
    if (!utf8.isEmpty()) {
        std::memcpy(frame.data() + 4, utf8.constData(), static_cast<size_t>(utf8.size()));
    }

    int remaining = effectiveTimeout - static_cast<int>(timer.elapsed());
    if (remaining <= 0 || !writeAllFd(fd, frame.constData(), static_cast<size_t>(frame.size()), remaining)) {
        ::close(fd);
        return false;
    }

    char ack[sizeof(kAckToken)] = {};
    remaining = effectiveTimeout - static_cast<int>(timer.elapsed());
    const bool ackOk = (remaining > 0) &&
                       readAllFd(fd, ack, sizeof(ack), remaining) &&
                       (std::memcmp(ack, kAckToken, sizeof(kAckToken)) == 0);

    ::close(fd);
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
    if (m_serverFd < 0) {
        return;
    }

    QStringList messages;
    const int ioTimeoutMs = 1000;

    for (;;) {
        int clientFd = ::accept4(m_serverFd, nullptr, nullptr, SOCK_CLOEXEC | SOCK_NONBLOCK);
        if (clientFd < 0) {
            if (errno == EINTR) {
                continue;
            }
            break;
        }

        char lenBuf[4] = {};
        if (readAllFd(clientFd, lenBuf, sizeof(lenBuf), ioTimeoutMs)) {
            const qint32 payloadLen = decodeLe32(lenBuf);
            if (payloadLen >= 0 && payloadLen <= kMaxFrameBytes) {
                QByteArray payload(payloadLen, Qt::Uninitialized);
                if (payloadLen == 0 ||
                    readAllFd(clientFd, payload.data(), static_cast<size_t>(payloadLen), ioTimeoutMs)) {
                    writeAllFd(clientFd, kAckToken, sizeof(kAckToken), ioTimeoutMs);
                    messages.append(QString::fromUtf8(payload));
                }
            }
        }
        ::close(clientFd);
    }

    for (int i = 0; i < messages.size(); ++i) {
        Q_EMIT messageReceived(messages.at(i));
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
