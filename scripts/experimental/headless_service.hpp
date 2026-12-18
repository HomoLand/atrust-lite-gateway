/*
 * Headless Qt5Core-only replacement for libQtSolutions_Service-head.so.
 *
 * Implements the foreground QtServiceBase ABI subset without daemonizing,
 * forking, or pulling in Qt5Network, Qt5Widgets, Qt5Gui, or X11 libraries.
 *
 * License: MIT
 */

#ifndef HEADLESS_SERVICE_HPP
#define HEADLESS_SERVICE_HPP

#include <QByteArray>
#include <QFlags>
#include <QString>

class QtServiceController {
public:
    enum StartupType {
        AutoStartup = 0,
        ManualStartup = 1
    };
};

class QtServiceBasePrivate;

class QtServiceBase {
public:
    enum MessageType {
        Success = 0,
        Error,
        Warning,
        Information
    };

    enum ServiceFlag {
        Default = 0x00,
        CanBeSuspended = 0x01,
        CannotBeStopped = 0x02,
        NeedsStopOnShutdown = 0x04
    };
    Q_DECLARE_FLAGS(ServiceFlags, ServiceFlag)

    QtServiceBase(int argc, char **argv, const QString &name);
    virtual ~QtServiceBase();

    QString serviceName() const;
    QString serviceDescription() const;
    void setServiceDescription(const QString &description);

    QtServiceController::StartupType startupType() const;
    void setStartupType(QtServiceController::StartupType startupType);

    ServiceFlags serviceFlags() const;
    void setServiceFlags(ServiceFlags flags);

    void logMessage(const QString &message,
                    MessageType type = Success,
                    int id = 0,
                    uint category = 0,
                    const QByteArray &data = QByteArray());

    int exec();

    static QtServiceBase *instance();

protected:
    // Exact vtable slot order (9 virtual entries / 11 vtable slots / 88 bytes on x86_64):
    //   slot 2/3: ~QtServiceBase()
    //   slot 4:   start()
    //   slot 5:   stop()
    //   slot 6:   pause()
    //   slot 7:   resume()
    //   slot 8:   processCommand(int)
    //   slot 9:   createApplication(int&, char**)
    //   slot 10:  executeApplication()
    virtual void start() = 0;
    virtual void stop();
    virtual void pause();
    virtual void resume();
    virtual void processCommand(int code);
    virtual void createApplication(int &argc, char **argv) = 0;
    virtual int executeApplication() = 0;

private:
    QtServiceBasePrivate *d_ptr;
};

Q_DECLARE_OPERATORS_FOR_FLAGS(QtServiceBase::ServiceFlags)

class QtServiceBasePrivate {
public:
    explicit QtServiceBasePrivate(const QString &name);
    ~QtServiceBasePrivate();

    QString serviceName;
    QString serviceDescription;
    QtServiceController::StartupType startupType;
    QtServiceBase::ServiceFlags serviceFlags;

    int argc;
    char **argv;
    int ownedArgc;
    char **ownedArgs;

    static QtServiceBase *instance;
};

#endif // HEADLESS_SERVICE_HPP
