/*
 * Headless Qt5Core-only replacement for libQtSolutions_Service-head.so.
 *
 * Runs the service lifecycle directly in the foreground without forking or
 * depending on Qt5Network.
 *
 * License: MIT
 */

#include "headless_service.hpp"

#include <cstddef>
#include <cstdio>
#include <cstring>

#if defined(__x86_64__)
static_assert(sizeof(QtServiceController::StartupType) == 4,
              "QtServiceController::StartupType must be 4 bytes");
static_assert(sizeof(QtServiceBase::ServiceFlags) == 4,
              "QtServiceBase::ServiceFlags must be 4 bytes");
static_assert(offsetof(QtServiceBasePrivate, serviceName) == 0x00,
              "QtServiceBasePrivate::serviceName must be at offset 0x00");
static_assert(offsetof(QtServiceBasePrivate, serviceDescription) == 0x08,
              "QtServiceBasePrivate::serviceDescription must be at offset 0x08");
static_assert(offsetof(QtServiceBasePrivate, startupType) == 0x10,
              "QtServiceBasePrivate::startupType must be at offset 0x10");
static_assert(offsetof(QtServiceBasePrivate, serviceFlags) == 0x14,
              "QtServiceBasePrivate::serviceFlags must be at offset 0x14");
static_assert(sizeof(QtServiceBase) == 16,
              "QtServiceBase must be 16 bytes (vptr + d_ptr at +0x08)");
#endif

QtServiceBase *QtServiceBasePrivate::instance = nullptr;

QtServiceBasePrivate::QtServiceBasePrivate(const QString &name)
    : serviceName(name),
      serviceDescription(),
      startupType(QtServiceController::AutoStartup),
      serviceFlags(QtServiceBase::Default),
      argc(0),
      argv(nullptr),
      ownedArgc(0),
      ownedArgs(nullptr)
{
}

QtServiceBasePrivate::~QtServiceBasePrivate()
{
    if (ownedArgs) {
        for (int i = 0; i < ownedArgc; ++i) {
            delete[] ownedArgs[i];
        }
        delete[] ownedArgs;
        ownedArgs = nullptr;
    }
    ownedArgc = 0;
    delete[] argv;
    argv = nullptr;
    argc = 0;
}

QtServiceBase::QtServiceBase(int argc, char **argv, const QString &name)
    : d_ptr(new QtServiceBasePrivate(name))
{
    if (argc > 0 && argv) {
        d_ptr->ownedArgc = argc;
        d_ptr->ownedArgs = new char *[static_cast<size_t>(argc)];
        d_ptr->argv = new char *[static_cast<size_t>(argc) + 1];
        for (int i = 0; i < argc; ++i) {
            const char *src = argv[i] ? argv[i] : "";
            const size_t len = std::strlen(src) + 1;
            char *copy = new char[len];
            std::memcpy(copy, src, len);
            d_ptr->ownedArgs[i] = copy;
            d_ptr->argv[i] = copy;
        }
        d_ptr->argv[argc] = nullptr;
        d_ptr->argc = argc;
    } else {
        d_ptr->ownedArgc = 1;
        d_ptr->ownedArgs = new char *[1];
        d_ptr->ownedArgs[0] = new char[1];
        d_ptr->ownedArgs[0][0] = '\0';
        d_ptr->argv = new char *[2];
        d_ptr->argv[0] = d_ptr->ownedArgs[0];
        d_ptr->argv[1] = nullptr;
        d_ptr->argc = 0;
    }

    QtServiceBasePrivate::instance = this;
}

QtServiceBase::~QtServiceBase()
{
    if (QtServiceBasePrivate::instance == this) {
        QtServiceBasePrivate::instance = nullptr;
    }
    delete d_ptr;
    d_ptr = nullptr;
}

QString QtServiceBase::serviceName() const
{
    return d_ptr ? d_ptr->serviceName : QString();
}

QString QtServiceBase::serviceDescription() const
{
    return d_ptr ? d_ptr->serviceDescription : QString();
}

void QtServiceBase::setServiceDescription(const QString &description)
{
    if (d_ptr) {
        d_ptr->serviceDescription = description;
    }
}

QtServiceController::StartupType QtServiceBase::startupType() const
{
    return d_ptr ? d_ptr->startupType : QtServiceController::AutoStartup;
}

void QtServiceBase::setStartupType(QtServiceController::StartupType startupType)
{
    if (d_ptr) {
        d_ptr->startupType = startupType;
    }
}

QtServiceBase::ServiceFlags QtServiceBase::serviceFlags() const
{
    return d_ptr ? d_ptr->serviceFlags : QtServiceBase::Default;
}

void QtServiceBase::setServiceFlags(ServiceFlags flags)
{
    if (d_ptr) {
        d_ptr->serviceFlags = flags;
    }
}

void QtServiceBase::logMessage(const QString &message,
                               MessageType type,
                               int id,
                               uint category,
                               const QByteArray &data)
{
    (void)id;
    (void)category;
    (void)data;

    const char *level = "INFO";
    switch (type) {
    case Success:
        level = "OK";
        break;
    case Error:
        level = "ERROR";
        break;
    case Warning:
        level = "WARN";
        break;
    case Information:
        level = "INFO";
        break;
    }

    const QByteArray nameUtf8 = serviceName().toUtf8();
    const QByteArray msgUtf8 = message.toUtf8();
    std::fprintf(stderr, "[QtService:%s] %s: %s\n",
                 level,
                 nameUtf8.constData(),
                 msgUtf8.constData());
}

int QtServiceBase::exec()
{
    if (!d_ptr) {
        return -1;
    }

    createApplication(d_ptr->argc, d_ptr->argv);
    start();
    const int rc = executeApplication();
    stop();
    return rc;
}

QtServiceBase *QtServiceBase::instance()
{
    return QtServiceBasePrivate::instance;
}

void QtServiceBase::stop()
{
}

void QtServiceBase::pause()
{
}

void QtServiceBase::resume()
{
}

void QtServiceBase::processCommand(int code)
{
    (void)code;
}
