/*
 * Copyright 2020 The Android Open Source Project
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *      http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

package androidx.startup;

import android.content.ComponentName;
import android.content.Context;
import android.content.pm.PackageManager;
import android.content.pm.ProviderInfo;
import android.os.Bundle;

import androidx.tracing.Trace;

import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;

/**
 * Replaces the class of androidx.startup in the common APK. The original one looks for the
 * initializers in the manifest of the app with its own class loader. Here that is the one of the
 * common APK, which doesn't know the classes of the app, and the app crashes when it starts. This
 * one uses the class loader of the app. Everything else is the same.
 */
public final class AppInitializer {
    private static final String SECTION_NAME = "Startup";

    private static volatile AppInitializer sInstance;
    private static final Object sLock = new Object();

    final Map<Class<?>, Object> mInitialized;
    final Set<Class<? extends Initializer<?>>> mDiscovered;
    final Context mContext;

    AppInitializer(Context context) {
        mContext = context.getApplicationContext();
        mDiscovered = new HashSet<>();
        mInitialized = new HashMap<>();
    }

    /** Returns the only instance of the app. */
    public static AppInitializer getInstance(Context context) {
        if (sInstance == null) {
            synchronized (sLock) {
                if (sInstance == null) {
                    sInstance = new AppInitializer(context);
                }
            }
        }
        return sInstance;
    }

    static void setDelegate(AppInitializer delegate) {
        synchronized (sLock) {
            sInstance = delegate;
        }
    }

    /** Runs an initializer and the ones which it needs, if that didn't happen before. */
    public <T> T initializeComponent(Class<? extends Initializer<T>> component) {
        return doInitialize(component);
    }

    /** Returns true if the initializer is in the manifest. */
    public boolean isEagerlyInitialized(Class<? extends Initializer<?>> component) {
        return mDiscovered.contains(component);
    }

    @SuppressWarnings("unchecked")
    <T> T doInitialize(Class<? extends Initializer<?>> component) {
        synchronized (sLock) {
            Object result = mInitialized.get(component);
            if (result == null) {
                result = doInitialize(component, new HashSet<Class<?>>());
            }
            return (T) result;
        }
    }

    @SuppressWarnings("unchecked")
    private <T> T doInitialize(Class<? extends Initializer<?>> component,
            Set<Class<?>> initializing) {
        final boolean isTracingEnabled = Trace.isEnabled();
        try {
            if (isTracingEnabled) {
                // getSimpleName() needs a lot of time
                Trace.beginSection(component.getSimpleName());
            }
            if (initializing.contains(component)) {
                throw new IllegalStateException(String.format(
                        "Cannot initialize %s. Cycle detected.", component.getName()));
            }
            Object result;
            if (!mInitialized.containsKey(component)) {
                initializing.add(component);
                try {
                    final Initializer<?> initializer =
                            (Initializer<?>) component.getDeclaredConstructor().newInstance();
                    final List<Class<? extends Initializer<?>>> dependencies =
                            initializer.dependencies();
                    for (Class<? extends Initializer<?>> dependency : dependencies) {
                        if (!mInitialized.containsKey(dependency)) {
                            doInitialize(dependency, initializing);
                        }
                    }
                    result = initializer.create(mContext);
                    initializing.remove(component);
                    mInitialized.put(component, result);
                } catch (Throwable throwable) {
                    throw new StartupException(throwable);
                }
            } else {
                result = mInitialized.get(component);
            }
            return (T) result;
        } finally {
            Trace.endSection();
        }
    }

    void discoverAndInitialize(Class<? extends InitializationProvider> initializationProvider) {
        try {
            Trace.beginSection(SECTION_NAME);
            final ComponentName provider = new ComponentName(mContext, initializationProvider);
            final ProviderInfo providerInfo = mContext.getPackageManager()
                    .getProviderInfo(provider, PackageManager.GET_META_DATA);
            discoverAndInitialize(providerInfo.metaData);
        } catch (PackageManager.NameNotFoundException exception) {
            throw new StartupException(exception);
        } finally {
            Trace.endSection();
        }
    }

    @SuppressWarnings("unchecked")
    void discoverAndInitialize(Bundle metadata) {
        final String startup = mContext.getString(R.string.androidx_startup);
        if (metadata == null) {
            return;
        }
        try {
            final Set<Class<?>> initializing = new HashSet<>();
            for (String key : metadata.keySet()) {
                if (startup.equals(metadata.getString(key, null))) {
                    // The original one is Class.forName(key)
                    final Class<?> clazz = Class.forName(key, true, mContext.getClassLoader());
                    if (Initializer.class.isAssignableFrom(clazz)) {
                        mDiscovered.add((Class<? extends Initializer<?>>) clazz);
                    }
                }
            }
            for (Class<? extends Initializer<?>> component : mDiscovered) {
                doInitialize(component, initializing);
            }
        } catch (ClassNotFoundException exception) {
            throw new StartupException(exception);
        }
    }
}
