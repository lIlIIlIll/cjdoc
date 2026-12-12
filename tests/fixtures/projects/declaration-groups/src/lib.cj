package declaration_groups

/**
 * 应用入口。
 * @summary[lang=en] Application entry.
 * @precondition 先配置应用。
 * @precondition[lang=en] Configure the application first.
 * @postcondition 配置保持不变。
 * @postcondition[lang=en] The configuration is preserved.
 * @deprecated # 应用迁移
 *
 * 使用替代入口。
 * @deprecated[lang=en] # Application migration
 *
 * Use the replacement entry point.
 * @group 10-application 应用 API
 */
public class Application {
    /**
     * 应用成员。
     * @param value 输入值。
     *
     * # 输入单位
     *
     * 按整数计数。
     * @param[lang=en] value Input value.
     *
     * # Input units
     *
     * Counted as whole numbers.
     * @return 原值。
     * @return[lang=en] The input value.
     * @group 10-application 应用 API
     */
    public func apply(value: Int64): Int64 { value }

    /**
     * 应用字符串。
     * @param value 输入文本。
     * @return 原文本。
     * @throws IllegalArgumentException 文本不合法时。
     * @group 10-application 应用 API
     *
     * @example String input
     * ```cangjie
     * let value = "input"
     * ```
     */
    public func apply(value: String): String { value }

    /**
     * 重载之后的普通成员。
     * @param value 输入值。
     * @return 原值。
     * @group 10-application 应用 API
     */
    public func zLast(value: Int64): Int64 { value }

    /**
     * 生成代码成员。
     * @group 20-generated-spi 生成代码 SPI
     * @deprecated # Migration
     *
     * [Migration guide](https://example.test/migration)
     * [Unsafe migration link](javascript:alert%281%29)
     */
    public func support(): Unit {}

    /**
     * 指定计数的生成代码成员。
     * @param count 调用次数。
     * @return 调用次数。
     * @group 20-generated-spi 生成代码 SPI
     */
    public func support(count: Int64): Int64 { count }

    /**
     * 生成代码版本。
     * @group 20-generated-spi 生成代码 SPI
     */
    public prop version: Int64 { get() { 1 } }
}

/**
 * 生成代码入口。
 * @group 20-generated-spi 生成代码 SPI
 */
public class Generated {}

/**
 * 第一方实现入口。
 * @group 30-first-party-internal 第一方内部接口
 */
public class InternalBridge {}

/** 未分组入口。 */
public func ungrouped(): Unit {}

/**
 * 纯文本标题。
 * @group 40-text <img src=x onerror=alert(1)>
 */
public func escapedTitle(): Unit {}

/**
 * 代码中的文本不声明分组。
 *
 * ```text
 * @group 99-fenced Fenced text
 * ```
 */
public func fenced(): Unit {}

/**
 * 不可见的所有者。
 * @group 90-hidden Hidden owner
 */
private class Hidden {
    /**
     * 不可见成员。
     * @group 90-hidden Hidden member
     */
    public func hidden(): Unit {}
}

/**
 * 应用函数。
 * @group 10-application 应用 API
 */
public func applicationFunction(): Unit {}

/**
 * 生成代码函数。
 * @group 20-generated-spi 生成代码 SPI
 */
public func generatedFunction(): Unit {}
