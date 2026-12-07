allprojects {
    repositories {
        google()
        mavenCentral()
    }
}

val newBuildDir: Directory =
    rootProject.layout.buildDirectory
        .dir("../../build")
        .get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
    afterEvaluate {
        val androidExt = extensions.findByName("android") ?: return@afterEvaluate
        val methods = androidExt.javaClass.methods
        methods
            .firstOrNull { it.name == "setNdkVersion" && it.parameterCount == 1 }
            ?.invoke(androidExt, "27.2.12479018")
        methods
            .firstOrNull { it.name == "setBuildToolsVersion" && it.parameterCount == 1 }
            ?.invoke(androidExt, "36.0.0")
        val setCompileSdkInt = methods.firstOrNull {
            it.name == "setCompileSdk" && it.parameterCount == 1 &&
                (it.parameterTypes[0] == Int::class.javaPrimitiveType ||
                    it.parameterTypes[0] == Integer::class.java)
        }
        if (setCompileSdkInt != null) {
            setCompileSdkInt.invoke(androidExt, 36)
        } else {
            methods.firstOrNull {
                it.name == "compileSdkVersion" && it.parameterCount == 1 &&
                    it.parameterTypes[0] == Int::class.javaPrimitiveType
            }?.invoke(androidExt, 36)
        }
    }
}
subprojects {
    project.evaluationDependsOn(":app")
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
